import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/data/host_system.dart';
import 'package:upgrade/platform/notifications/pin_alerts.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/data/repositories/shell_tab_repository.dart';
import 'package:upgrade/data/shell_snapshot_store.dart';
import 'package:upgrade/design/components/dot_spinner.dart';
import 'package:upgrade/features/shell/host_shell_screen.dart';
import 'package:upgrade/features/shell/session/shell_sessions.dart';
import 'package:upgrade/platform/herdr/herdr_client.dart';
import 'package:upgrade/platform/links/host_link_probe.dart';
import 'package:upgrade/platform/shell/host_system.dart';
import 'package:upgrade/platform/shell/remote_shell.dart';
import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/shell/shell_connection.dart';
import 'package:upgrade/platform/shell/shell_launch.dart';
import 'package:upgrade/platform/shell/view_report.dart';
import 'package:upgrade/platform/vnc/keysyms.dart';
import 'package:upgrade/features/shell/shell_terminal.dart';
import 'package:flterm/flterm.dart';
import 'package:upgrade/application/providers.dart';

import '../../../support/fake_shell.dart';
import '../../../support/reasons.dart';
import '../../../support/shell_route.dart' show noWorkspaces;
import '../../../support/themed_app.dart';

Matcher _failure(HostFailureKind kind, String detail) => isA<HostFailure>()
    .having((failure) => failure.kind, 'kind', kind)
    .having((failure) => failure.detail, 'detail', detail);

const _pine = Host(
  id: 'h1',
  name: 'pine',
  address: '100.64.0.1',
  port: 22,
  user: 'alex',
  keyId: 'key-1',
);

const _oak = Host(
  id: 'h2',
  name: 'oak',
  address: '100.64.0.2',
  port: 357,
  user: 'alex',
  keyId: 'key-1',
);

/// The store dials on a microtask.
Future<void> _settle() => Future<void>.delayed(Duration.zero);

int _systemProbes(FakeShellConnection connection) => connection.execs
    .where((exec) => exec.command.contains(systemProbeScript))
    .length;

String _text(TerminalController terminal) {
  final formatter = terminal.createFormatter(format: FormatterFormat.plain);
  try {
    return formatter.format();
  } finally {
    formatter.dispose();
  }
}

Future<void> _restored(WidgetTester tester, ShellSession session) async {
  for (var i = 0; i < 100; i++) {
    if (session.terminal.restoration != RestorationState.restoring) return;
    await tester.pump(const Duration(milliseconds: 10));
  }
}

Future<void> _pumpView(WidgetTester tester, ShellSession session, Size size) =>
    tester.pumpWidget(
      Theme(
        data: testTheme,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox.fromSize(
              size: size,
              child: ShellTerminalView(session: session, fontSize: 12),
            ),
          ),
        ),
      ),
    );

class _DelayedShellTabs extends InMemoryShellTabRepository {
  final release = Completer<void>();
  var started = false;

  @override
  Future<void> open(
    String hostId,
    int number, {
    String? remoteSession,
    String? herdrSession,
    String? herdrPane,
    String? launch,
    bool ownConnection = false,
    DateTime? openedAt,
  }) async {
    started = true;
    await release.future;
    await super.open(
      hostId,
      number,
      remoteSession: remoteSession,
      herdrSession: herdrSession,
      herdrPane: herdrPane,
      launch: launch,
      ownConnection: ownConnection,
      openedAt: openedAt,
    );
  }
}

/// The store's own clock is the test binding's inside [testWidgets], so a reconnect's
/// wait is advanced by pumping rather than waited out.
Future<void> _pumpDial(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

/// Runs a live session's whole schedule out with nothing answering. Leaves the transport
/// refusing.
Future<void> _spend(
  WidgetTester tester,
  FakeShellTransport transport,
  ShellSession session,
) async {
  transport.refuse = const HostFailure(HostFailureKind.unreachable);
  transport.opened.single.drop();
  await tester.pump();
  for (final delay in shellReconnectDelays) {
    expect(session.state, isA<ShellDropped>());
    await tester.pump(delay);
    await _pumpDial(tester);
  }
}

void main() {
  test('numbers run from one in open order and are never reused', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final first = sessions.open(intent: testIntent(), _pine)!;
    final second = sessions.open(intent: testIntent(), _pine)!;
    final third = sessions.open(intent: testIntent(), _pine)!;
    expect([first.number, second.number, third.number], [1, 2, 3]);

    await _settle();
    await sessions.close(intent: testIntent(), _pine.id, second);
    final fourth = sessions.open(intent: testIntent(), _pine)!;

    expect(fourth.number, 4);
    expect(sessions.forHost(_pine.id).map((session) => session.number), [
      1,
      3,
      4,
    ]);
  });

  test('an edited host reaches the tabs already open on it', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final first = sessions.open(intent: testIntent(), _pine)!;
    final second = sessions.open(intent: testIntent(), _pine)!;
    sessions.open(intent: testIntent(), _oak);
    await _settle();
    var told = 0;
    sessions.addListener(() => told++);
    var tabTold = 0;
    first.addListener(() => tabTold++);

    sessions.syncHosts(const [_pine, _oak]);
    expect(told, 0);
    expect(tabTold, 0);

    const renamed = Host(
      id: 'h1',
      name: 'MARK',
      address: '100.64.0.1',
      port: 22,
      user: 'alex',
      keyId: 'key-1',
    );
    sessions.syncHosts(const [renamed, _oak]);

    expect(first.host.name, 'MARK');
    expect(second.host.name, 'MARK');
    expect(
      [for (final (host, _) in sessions.openHosts) host.name],
      ['MARK', 'oak'],
    );
    expect(told, 1);
    expect(tabTold, 1);

    final third = sessions.open(intent: testIntent(), _pine)!;
    expect(third.host.name, 'MARK');
  });

  test("a directory is the tab's command, not a typed line", () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(
      intent: testIntent(),
      _pine,
      command: shellIn('/srv/gate'),
    )!;
    await _settle();

    expect(session.command, "cd '/srv/gate' && exec \$SHELL -l");
    expect(transport.commands, [
      shellMarked(session.mark, command: session.command),
    ]);
    // A line written at a login shell races whatever that shell reads before its prompt.
    expect(transport.opened.single.written, isEmpty);
  });

  test('a plain session writes nothing on its own', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    sessions.open(intent: testIntent(), _pine);
    await _settle();

    expect(transport.opened.single.written, isEmpty);
  });

  test('a live shell asks its host what system it runs, once', () async {
    final transport = FakeShellTransport()
      ..opening = (connection) =>
          connection.answerWith('Linux\nNAME=NixOS\nID=nixos\n');
    final recorded = <(String, HostSystem)>[];
    final sessions = fakeShellSessions(
      transport,
      recordSystem: (hostId, system) async => recorded.add((hostId, system)),
    );

    sessions.open(intent: testIntent(), _pine);
    sessions.open(intent: testIntent(), _pine);
    await _settle();
    await _settle();

    expect(recorded, [('h1', HostSystem.nixos)]);
    expect(transport.opened.map(_systemProbes), [1, 0]);
  });

  test('a known system is not written again', () async {
    final transport = FakeShellTransport()
      ..opening = (connection) => connection.answerWith('Darwin\n');
    final recorded = <(String, HostSystem)>[];
    final sessions = fakeShellSessions(
      transport,
      recordSystem: (hostId, system) async => recorded.add((hostId, system)),
    );

    sessions.open(
      intent: testIntent(),
      const Host(
        id: 'h1',
        name: 'pine',
        address: '100.64.0.1',
        port: 22,
        user: 'alex',
        keyId: 'key-1',
        system: HostSystem.darwin,
      ),
    );
    await _settle();
    await _settle();

    expect(_systemProbes(transport.opened.single), 1);
    expect(recorded, isEmpty);
  });

  test('a probe that fails is asked again on the next shell', () async {
    final transport = FakeShellTransport()
      ..opening = (connection) => connection.answerWith('', exitCode: 1);
    final recorded = <(String, HostSystem)>[];
    final sessions = fakeShellSessions(
      transport,
      recordSystem: (hostId, system) async => recorded.add((hostId, system)),
    );

    sessions.open(intent: testIntent(), _pine);
    await _settle();
    await _settle();
    sessions.open(intent: testIntent(), _pine);
    await _settle();
    await _settle();

    expect(transport.opened.map(_systemProbes), [1, 1]);
    expect(recorded, isEmpty);
  });

  testWidgets('the spinner holds the page until the host draws on it', (
    tester,
  ) async {
    final transport = FakeShellTransport()..stall = true;
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpView(tester, session, const Size(400, 600));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(DotSpinner), findsNothing);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byType(DotSpinner), findsOneWidget);

    transport.land();
    await _pumpDial(tester);
    expect(session.state, isA<ShellLive>());
    expect(find.byType(DotSpinner), findsOneWidget);

    transport.opened.single.emit('\$ ');
    await _pumpDial(tester);
    expect(find.byType(DotSpinner), findsNothing);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a dial that fails takes the spinner with it', (tester) async {
    final transport = FakeShellTransport()..stall = true;
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpView(tester, session, const Size(400, 600));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byType(DotSpinner), findsOneWidget);

    session.state = const ShellFailed(HostFailureKind.keyRejected);
    session.changed();
    await tester.pump();
    expect(find.byType(DotSpinner), findsNothing);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('the ninth session is the last one a host can open', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    for (var i = 0; i < 9; i++) {
      expect(sessions.open(intent: testIntent(), _pine), isNotNull);
    }
    expect(sessions.canOpen(_pine.id), isFalse);
    expect(sessions.open(intent: testIntent(), _pine), isNull);
    expect(sessions.forHost(_pine.id), hasLength(9));
    await _settle();
  });

  test('closing drops exactly one session and closes its connection', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final first = sessions.open(intent: testIntent(), _pine)!;
    final second = sessions.open(intent: testIntent(), _pine)!;
    await _settle();

    await sessions.close(intent: testIntent(), _pine.id, first);

    expect(sessions.forHost(_pine.id), [second]);
    expect(transport.opened.first.closed, isTrue);
    expect(transport.opened.last.closed, isFalse);
  });

  test('a close the connection refuses leaves the tab as it was', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    transport.opened.single.accepting = false;

    await sessions.close(intent: testIntent(), _pine.id, session);

    expect(sessions.forHost(_pine.id), [session]);
    expect(transport.opened.single.closes, isEmpty);
    expect(transport.opened.single.closed, isFalse);
  });

  testWidgets('a reconnect reopens in the slot the session already holds', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    final terminal = session.terminal;
    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(sessions.forHost(_pine.id), [session]);
    expect(session.number, 1);
    expect(session.terminal, same(terminal));
    expect(session.state, isA<ShellLive>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('the host is readied before the first dial and not on a '
      'reconnect', (tester) async {
    final transport = FakeShellTransport();
    final readied = <String>[];
    final sessions = fakeShellSessions(
      transport,
      beforeDial: (host) async {
        readied.add(host.id);
        return Host(
          id: host.id,
          name: host.name,
          address: host.address,
          port: 26009,
          user: host.user,
          keyId: host.keyId,
        );
      },
    );
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(readied, [_pine.id]);
    expect(transport.ports.first, 26009);
    expect(session.state, isA<ShellLive>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('a host that could not be readied fails without a dial', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(
      transport,
      beforeDial: (_) async => throw StateError('sshd exited 255'),
    );

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    await _settle();

    final failure = session.state.failure!;
    expect(failure.kind, HostFailureKind.unreachable);
    expect(failure.detail, contains('sshd exited 255'));
    expect(transport.ports, isEmpty);
  });

  test('bytes flow both ways through the connection', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    final connection = transport.opened.single;

    connection.emit('upgrade');
    await _settle();
    expect(_text(session.terminal), contains('upgrade'));

    sessions.send(session, Uint8List.fromList([0x03]));
    expect(connection.writes.single, [0x03]);
  });

  test(
    'submitting or cancelling input clears a voice send suggestion',
    () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      session.prompt.landed();
      sessions.send(session, Uint8List.fromList([0x61]));
      expect(session.prompt.offersSend, isTrue);

      sessions.send(session, Uint8List.fromList([0x0d]));
      expect(session.prompt.offersSend, isFalse);
      expect(transport.opened.single.writes.last, [0x0d]);

      session.prompt.landed();
      sessions.send(session, Uint8List.fromList([0x03]));
      expect(session.prompt.offersSend, isFalse);

      session.prompt.landed();
      sessions.send(session, Uint8List.fromList([0x15]));
      expect(session.prompt.offersSend, isFalse);
    },
  );

  test(
    'a snapshot replaces the terminal and later bytes land on the new one',
    () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;
      final first = session.terminal;
      connection.emit('stale');
      await _settle();

      final source = TerminalController()..write(utf8.encode('restored'));
      final snapshot = source.snapshot();
      source.dispose();
      connection.emitSnapshot(snapshot);
      await _settle();
      await session.terminal.restored;

      expect(session.terminal, isNot(same(first)));
      expect(_text(session.terminal), contains('restored'));
      expect(_text(session.terminal), isNot(contains('stale')));

      connection.emit(' after');
      await _settle();
      expect(_text(session.terminal), contains('restored after'));
    },
  );

  test('a character split across two reads survives the boundary', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    final connection = transport.opened.single;

    // The two bytes of `ñ`, arriving as two reads the way a busy channel delivers them.
    connection.emitBytes([0xC3]);
    await _settle();
    connection.emitBytes([0xB1]);
    await _settle();

    expect(_text(session.terminal), contains('ñ'));
  });

  test('an armed modifier reaches what the keyboard types, once', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    final connection = transport.opened.single;

    sessions.arm(session, {StickyModifier.ctrl});
    session.terminal.sendText('c');

    expect(connection.writes.single, [0x03]);
    expect(session.sticky, isEmpty);

    session.terminal.sendText('c');
    expect(connection.writes.last, [0x63]);
  });

  group('a modifier armed for more than one key', () {
    test('two keys go through it, and the third does not', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);
      session.terminal.sendText('d');
      expect(session.sticky, {StickyModifier.ctrl});
      expect(session.stickyRepeat, 1);

      session.terminal.sendText('d');
      expect(session.sticky, isEmpty);
      expect(session.stickyRepeat, 1);

      session.terminal.sendText('d');

      expect(connection.writes, [
        [0x04],
        [0x04],
        [0x64],
      ]);
    });

    test('a key off the bar spends one of the count too', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      sessions.arm(session, {StickyModifier.alt}, repeat: 2);
      sessions.send(session, Uint8List.fromList([0x1b, 0x5b, 0x41]));

      expect(session.sticky, {StickyModifier.alt});
      expect(session.stickyRepeat, 1);

      sessions.send(session, Uint8List.fromList([0x1b, 0x5b, 0x41]));
      expect(session.sticky, isEmpty);
    });

    test(
      'what the terminal answers on its own is not one of the keys',
      () async {
        final transport = FakeShellTransport();
        final sessions = fakeShellSessions(transport);

        final session = sessions.open(intent: testIntent(), _pine)!;
        await _settle();
        final connection = transport.opened.single;

        sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);
        // DSR 6, "where is the cursor".
        connection.emit('\x1b[6n');
        await _settle();

        expect(session.sticky, {StickyModifier.ctrl});
        expect(session.stickyRepeat, 2);

        session.terminal.sendText('d');
        session.terminal.sendText('d');

        expect(connection.writes, [
          utf8.encode('\x1b[1;1R'),
          [0x04],
          [0x04],
        ]);
      },
    );

    test('every query the terminal answers leaves the count alone', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      sessions.arm(session, {StickyModifier.ctrl}, repeat: 3);
      // Device attributes, operating status, cursor position, size: every reply the
      // terminal makes without being typed at.
      for (final query in [
        '\x1b[c',
        '\x1b[>c',
        '\x1b[5n',
        '\x1b[6n',
        '\x1b[18t',
      ]) {
        connection.emit(query);
      }
      await _settle();
      expect(connection.writes, hasLength(5));

      expect(session.stickyRepeat, 3);
      expect(session.sticky, {StickyModifier.ctrl});
    });

    test('ALT is not put in front of a reply', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      sessions.arm(session, {StickyModifier.alt}, repeat: 2);
      connection.emit('\x1b[6n');
      await _settle();

      expect(connection.writes, [utf8.encode('\x1b[1;1R')]);
    });

    testWidgets('a mouse report is not one of the keys either', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      final connection = transport.opened.single;
      await _pumpView(tester, session, const Size(400, 600));

      // Mouse reporting on, as an agent on the alternate screen leaves it.
      connection.emit('\x1b[?1000h');
      await _pumpDial(tester);
      sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);
      await tester.tapAt(const Offset(40, 40), kind: PointerDeviceKind.mouse);
      await tester.pump();

      expect(session.sticky, {StickyModifier.ctrl});
      expect(session.stickyRepeat, 2);
      expect(connection.writes, isNotEmpty);
      for (final report in connection.writes) {
        expect(report.take(3), [0x1b, 0x5b, 0x4d]);
      }

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a report is told from a key by its shape alone', () {
      bool report(String text) => isViewReport(utf8.encode(text));

      expect(report('\x1b[<0;12;4M'), isTrue);
      expect(report('\x1b[<0;12;4m'), isTrue);
      expect(report('\x1b[<65;3;9M'), isTrue);
      expect(report('\x1b[M !"'), isTrue);
      expect(report('\x1b[32;12;4M'), isTrue);
      expect(report('\x1b[I'), isTrue);
      expect(report('\x1b[O'), isTrue);

      expect(report('\x1b[A'), isFalse);
      expect(report('\x1b[1;5A'), isFalse);
      expect(report('\x1b[3~'), isFalse);
      expect(report('\x1bOM'), isFalse);
      expect(report('M'), isFalse);
      expect(report('\x1b[200~ls\x1b[201~'), isFalse);
    });

    test('plain Mosh shells may disable mouse reporting', () async {
      final transport = FakeShellTransport()..transport = ShellTransport.mosh;
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      final connection = transport.opened.single;
      connection.emit('\x1b[?1002h\x1b[?1002l\x1b[?1006h');
      await _settle();

      expect(session.terminal.mouseTracking, MouseTracking.none);
      expect(connection.writes, isEmpty);
      expect(session.terminal.activeScreen, TerminalScreen.primary);
    });

    test('a Herdr pane over Mosh starts in the alternate buffer', () async {
      final transport = FakeShellTransport()..transport = ShellTransport.mosh;
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(
        intent: testIntent(),
        _pine,
        command: 'attach',
        pane: const (session: 'default', pane: 'w1:p1'),
      )!;
      await _settle();

      expect(session.terminal.activeScreen, TerminalScreen.alternate);
    });

    test('Herdr over SSH may disable mouse reporting', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(
        intent: testIntent(),
        _pine,
        command: 'attach',
        pane: const (session: 'default', pane: 'w1:p1'),
      )!;
      await _settle();

      final connection = transport.opened.single;
      connection.emit('\x1b[?1002h\x1b[?1002l\x1b[?1006h');
      await _settle();

      expect(session.terminal.mouseTracking, MouseTracking.none);
      expect(connection.writes, isEmpty);
      expect(session.terminal.activeScreen, TerminalScreen.primary);
    });

    test('a paste is one key, however long it is', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);
      session.terminal.paste('abc');

      expect(session.stickyRepeat, 1);
      expect(session.sticky, {StickyModifier.ctrl});
    });

    test('every change to the count reaches whatever is drawing it', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      var notices = 0;
      session.addListener(() => notices++);

      sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);
      expect(notices, 1);
      session.terminal.sendText('d');
      expect(notices, 2);
      session.terminal.sendText('d');
      expect(notices, 3);
      session.terminal.sendText('d');
      expect(notices, 3);
    });

    test('an empty arming carries no count', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      sessions.arm(session, {StickyModifier.ctrl}, repeat: 3);
      sessions.arm(session, const {}, repeat: 3);

      expect(session.sticky, isEmpty);
      expect(session.stickyRepeat, 1);
    });

    test('one session\'s count is not another\'s', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      sessions.arm(first, {StickyModifier.ctrl}, repeat: 2);
      sessions.activate(_pine.id, second);

      expect(second.sticky, isEmpty);
      expect(second.stickyRepeat, 1);

      sessions.activate(_pine.id, first);
      expect(first.sticky, {StickyModifier.ctrl});
      expect(first.stickyRepeat, 2);
    });

    test('a closed session takes its count with it', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      sessions.arm(session, {StickyModifier.ctrl}, repeat: 3);

      await sessions.close(intent: testIntent(), _pine.id, session);

      expect(session.sticky, isEmpty);
      expect(session.stickyRepeat, 1);
    });
  });

  group('a modifier held down', () {
    test('every key goes through it and it stays up', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      sessions.arm(session, {StickyModifier.ctrl}, locked: true);
      session.terminal.sendText('d');
      session.terminal.sendText('d');
      session.terminal.sendText('d');

      expect(session.sticky, {StickyModifier.ctrl});
      expect(session.stickyLocked, isTrue);
      expect(connection.writes, [
        [0x04],
        [0x04],
        [0x04],
      ]);
    });

    test('a key off the bar spends nothing either', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      sessions.arm(session, {StickyModifier.alt}, locked: true);
      sessions.send(session, Uint8List.fromList([0x1b, 0x5b, 0x41]));
      sessions.send(session, Uint8List.fromList([0x1b, 0x5b, 0x41]));

      expect(session.sticky, {StickyModifier.alt});
      expect(session.stickyLocked, isTrue);
    });

    test('an empty arming carries no latch', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      sessions.arm(session, {StickyModifier.ctrl}, locked: true);
      sessions.arm(session, const {}, locked: true);

      expect(session.sticky, isEmpty);
      expect(session.stickyLocked, isFalse);
    });

    testWidgets('a reconnect drops the latch with the set', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      sessions.arm(session, {StickyModifier.ctrl}, locked: true);

      transport.opened.single.drop();
      await tester.pump();

      expect(session.sticky, isEmpty);
      expect(session.stickyLocked, isFalse);

      await tester.pump(shellReconnectDelays.first);
      await _pumpDial(tester);

      expect(session.sticky, isEmpty);
      expect(session.stickyLocked, isFalse);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });
  });

  testWidgets('the return the keyboard sends goes out as a carriage return', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    await _pumpView(tester, session, const Size(400, 600));
    session.focusNode.requestFocus();
    await tester.pump();

    session.terminal.sendText('ls');
    await tester.testTextInput.receiveAction(TextInputAction.newline);
    await tester.pump(const Duration(seconds: 1));

    expect(transport.opened.single.written, 'ls\r');

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('a paste goes out whole, with its line breaks as returns', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();

    session.terminal.paste('uname -a\n');

    expect(transport.opened.single.written, 'uname -a\r');
  });

  test('what the shell calls itself becomes the session title', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    expect(session.title, isNull);

    transport.opened.single.emit('\x1b]0;alex@oak: ~\x07');
    await _settle();

    expect(session.title, 'alex@oak: ~');
  });

  testWidgets('a reconnected session starts without the last one\'s title or '
      'keys', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    transport.opened.single.emit('\x1b]0;alex@oak: ~\x07');
    await _pumpDial(tester);
    sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.title, isNull);
    expect(session.sticky, isEmpty);
    expect(session.stickyRepeat, 1);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a reconnect takes the dead application\'s mouse reporting and '
      'its screen with it', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.emit('\x1b[?1049h\x1b[?1002h\x1b[?1006h');
    await _pumpDial(tester);
    expect(session.terminal.mouseTracking, isNot(MouseTracking.none));
    expect(session.terminal.activeScreen, TerminalScreen.alternate);

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.terminal.mouseTracking, MouseTracking.none);
    expect(session.terminal.activeScreen, TerminalScreen.primary);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a pane that outlived the link keeps what its application set', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    const pane = (session: 'lab', pane: 'w22:p1');
    final session = sessions.open(
      intent: testIntent(),
      _pine,
      command: 'attach',
      pane: pane,
    )!;
    await _pumpDial(tester);

    transport.opened.single.emit('\x1b[?1002h\x1b[?1006h');
    await _pumpDial(tester);

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.terminal.mouseTracking, isNot(MouseTracking.none));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('a tab opened on a pane is the one the store hands back for it', () {
    final sessions = fakeShellSessions(FakeShellTransport());

    const pane = (session: 'lab', pane: 'w22:p1');
    final bare = sessions.open(intent: testIntent(), _pine)!;
    final attached = sessions.open(
      intent: testIntent(),
      _pine,
      command: 'attach',
      pane: pane,
    )!;
    sessions.open(intent: testIntent(), _oak, command: 'attach', pane: pane);

    expect(bare.pane, isNull);
    expect(attached.pane, pane);
    expect(sessions.holding(_pine.id, pane), same(attached));
    expect(
      sessions.holding(_pine.id, (session: 'lab', pane: 'w26:p1')),
      isNull,
    );
    expect(
      sessions.holding(_pine.id, (session: 'default', pane: 'w22:p1')),
      isNull,
    );
    expect(sessions.holding(_oak.id, pane), isNot(same(attached)));
  });

  testWidgets('a reconnect comes back on the same pane', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    const pane = (session: 'lab', pane: 'w22:p1');
    final session = sessions.open(
      intent: testIntent(),
      _pine,
      command: 'attach',
      pane: pane,
    )!;
    await _pumpDial(tester);
    expect(sessions.holding(_pine.id, pane), same(session));

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.pane, pane);
    expect(sessions.holding(_pine.id, pane), same(session));
    final marked = shellMarked(session.mark, command: 'attach');
    expect(transport.commands, [marked, marked]);
    expect(transport.opened.last.written, isEmpty);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a resize is forwarded once per size', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single;

    await _pumpView(tester, session, const Size(400, 600));
    await _pumpView(tester, session, const Size(401, 600));
    await _pumpView(tester, session, const Size(600, 600));

    expect(connection.resizes, hasLength(2));
    expect(
      connection.resizes.last[0],
      greaterThan(connection.resizes.first[0]),
    );
    expect(connection.resizes.last[1], connection.resizes.first[1]);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a size the view settles on mid-dial reaches the remote', (
    tester,
  ) async {
    final transport = FakeShellTransport()..stall = true;
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    await _pumpView(tester, session, const Size(600, 600));
    transport.land();
    await _pumpDial(tester);

    final dialed = transport.sizes.single;
    final connection = transport.opened.single;
    expect(connection.resizes, hasLength(1));
    expect(connection.resizes.single, isNot(dialed));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('the exit code becomes the exited state', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    expect(session.state, isA<ShellLive>());

    transport.opened.single.exit(130);
    await _settle();

    expect(session.state, isA<ShellExited>());
    expect((session.state as ShellExited).code, 130);
  });

  test('a missing key is a rejected key and nothing is dialled', () async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport, privateKey: null);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();

    expect(session.state, isA<ShellFailed>());
    expect((session.state as ShellFailed).kind, HostFailureKind.keyRejected);
    expect(transport.opened, isEmpty);
    expect(transport.sizes, isEmpty);
  });

  test('a failure carries the words the transport failed with', () async {
    final transport = FakeShellTransport()
      ..refuse = const HostFailure(
        HostFailureKind.keyRejected,
        detail: 'SSHAuthFailError: publickey',
      );
    final sessions = fakeShellSessions(transport);

    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();

    final state = session.state as ShellFailed;
    expect(state.kind, HostFailureKind.keyRejected);
    expect(state.detail, 'SSHAuthFailError: publickey');
  });

  testWidgets('a machine that did not answer names the dial in its detail', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    transport.refuse = const HostFailure(
      HostFailureKind.unreachable,
      detail: 'connection refused',
    );
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    for (final delay in shellReconnectDelays) {
      expect(session.state, isA<ShellDropped>());
      await tester.pump(delay);
      await _pumpDial(tester);
    }

    final state = session.state as ShellWaiting;
    expect(state.kind, HostFailureKind.unreachable);
    expect(state.detail, 'alex@100.64.0.1:22 · connection refused');

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('an error nobody mapped keeps its own words', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop(StateError('no route to host'));
    await tester.pump();
    sessions.stopReconnect(session);
    await tester.pump();

    final state = session.state as ShellFailed;
    expect(state.kind, HostFailureKind.streamClosed);
    expect(state.detail, contains('no route to host'));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a shell that came back carries no detail', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop(StateError('gone'));
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);
    expect(session.state, isA<ShellLive>());

    transport.opened.last.drop(const HostFailure(HostFailureKind.keyRejected));
    await tester.pump();

    expect((session.state as ShellFailed).detail, isNull);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('every failure carries the reason line the header draws', () {
    expect(HostFailureKind.unreachable.line.on('PINE'), 'pine unreachable');
    expect(HostFailureKind.unresolved.line.on('PINE'), 'pine unresolved');
    expect(HostFailureKind.keyRejected.line.on('PINE'), 'key rejected');
    expect(HostFailureKind.shellRefused.line.on('PINE'), 'shell refused');
    expect(HostFailureKind.streamClosed.line.on('PINE'), 'stream closed');
  });

  testWidgets('the store keeps its sessions across a route dispose', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);

    await tester.pumpWidget(
      ProviderScope(
        retry: noRetry,
        overrides: [
          shellSessionsProvider.overrideWithValue(sessions),
          noWorkspaces,
        ],
        child: MaterialApp(
          theme: testTheme,
          home: HostShellRoute(host: _pine, intent: testIntent()),
        ),
      ),
    );
    await tester.pump();
    expect(sessions.forHost(_pine.id), hasLength(1));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    expect(sessions.forHost(_pine.id), hasLength(1));
    expect(transport.opened.single.closed, isFalse);
  });

  testWidgets('a live shell that loses its link is dialled again', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    expect(session.state, isA<ShellLive>());

    transport.opened.single.drop();
    await tester.pump();

    expect(session.state, isA<ShellDropped>());
    expect((session.state as ShellDropped).attempt, 1);
    expect(transport.opened, hasLength(1));

    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.state, isA<ShellLive>());
    expect(transport.opened, hasLength(2));
    expect(_text(session.terminal), contains('-- reconnected --'));
    expect(transport.verifiers.last?.prompt, isNull);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a channel that fails with no exit is dialled again', (
    tester,
  ) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.fail();
    await tester.pump();

    expect(session.state, isA<ShellDropped>());
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);
    expect(session.state, isA<ShellLive>());
    expect(transport.opened, hasLength(2));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a dropped tab carries the cause of its drop', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop(
      const HostFailure(HostFailureKind.streamClosed, detail: 'pty ended'),
    );
    await tester.pump();

    expect(session.state, isA<ShellDropped>());
    expect(session.state.failure, (
      kind: HostFailureKind.streamClosed,
      detail: 'pty ended',
    ));

    transport.refuse = const HostFailure(
      HostFailureKind.unreachable,
      detail: 'connection refused',
    );
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect((session.state as ShellDropped).attempt, 2);
    expect(session.state.failure?.kind, HostFailureKind.unreachable);
    expect(session.state.failure?.detail, contains('connection refused'));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a key store that throws fails the tab instead of holding it '
      'at CONNECTING', (tester) async {
    final transport = FakeShellTransport();
    var locked = false;
    final sessions = ShellSessions(
      readPrivateKey: (_) async {
        if (locked) throw StateError('keystore locked');
        return 'PRIVATE KEY';
      },
      keyPins: HostKeyPins(store: (_, _) async {}, forget: (_) async {}),
      open: transport.open,
    );
    locked = true;
    final first = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    expect(first.state, isA<ShellFailed>());
    expect(first.state.failure?.kind, HostFailureKind.keyRejected);
    expect(first.state.failure?.detail, contains('keystore locked'));
    expect(transport.opened, isEmpty);

    locked = false;
    final second = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    locked = true;
    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(second.state, isA<ShellFailed>());
    expect(transport.opened, hasLength(1));

    await sessions.close(intent: testIntent(), _pine.id, first);
    await sessions.close(intent: testIntent(), _pine.id, second);
  });

  testWidgets(
    'a connection that throws while being set up is dropped, and a wake dials again',
    (tester) async {
      final transport = FakeShellTransport()
        ..opening = (connection) {
          connection.resizeRefused = const SocketException('pty gone');
        };
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      session.measuredCell(8, 16);
      await _pumpDial(tester);

      final first = transport.opened.single;
      expect(first.discarded, isTrue);
      expect(session.connection, isNull);
      expect(session.state, isA<ShellWaiting>());

      transport.opening = null;
      sessions.wakeAll(AppResumed(testSignal()));
      await _pumpDial(tester);

      expect(transport.opened, hasLength(2));
      expect(session.connection, same(transport.opened.last));
      expect(session.state, isA<ShellLive>());

      await sessions.close(intent: testIntent(), _pine.id, session);
    },
  );

  testWidgets('a Mosh dial that lands after STOP ends the server it started', (
    tester,
  ) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.stall = true;
    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);
    sessions.stopReconnect(session);
    transport.land();
    await _pumpDial(tester);

    final late = transport.opened.last;
    expect(transport.opened, hasLength(2));
    expect(late.terminated, [session.tab]);
    expect(late.discarded, isTrue);
    expect(session.state, isA<ShellFailed>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('an engine tab writes its reconnect line into the screen that '
      'replaces it', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.engine;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(transport.opened, hasLength(2));
    expect(_text(session.terminal), isNot(contains('-- reconnected --')));

    final source = TerminalController()..write(utf8.encode('restored'));
    final snapshot = source.snapshot();
    source.dispose();
    transport.opened.last.emitSnapshot(snapshot);
    await tester.pump();
    await _restored(tester, session);

    expect(_text(session.terminal), contains('restored'));
    expect(_text(session.terminal), contains('-- reconnected --'));

    final again = TerminalController()..write(utf8.encode('later'));
    final second = again.snapshot();
    again.dispose();
    transport.opened.last.emitSnapshot(second);
    await tester.pump();
    await _restored(tester, session);
    expect(_text(session.terminal), isNot(contains('-- reconnected --')));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a rex tab dials its target, answers no query and comes back '
      'unmarked', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.rex;
    final sessions = fakeShellSessions(transport);
    final target = RexNamed('phone');
    final session = sessions.open(
      intent: testIntent(),
      _pine,
      launch: RexLaunch(target),
    )!;
    await _pumpDial(tester);
    expect(transport.rexTargets, [target]);

    final connection = transport.opened.single;
    connection.emit('\x1b[c\x1b[6n');
    await tester.pump();
    expect(connection.writes, isEmpty);

    connection.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);
    expect(transport.rexTargets, [target, target]);
    expect(_text(session.terminal), isNot(contains('-- reconnected --')));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a screen drawn for the view after a smaller host snapshot '
      'lands whole', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.engine;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single;
    await _pumpView(tester, session, const Size(600, 600));
    final [columns, rows] = connection.resizes.last;
    final resized = connection.resizes.length;

    final source = TerminalController(
      config: const TerminalConfig(cols: 20, rows: 5),
    );
    final snapshot = source.snapshot();
    source.dispose();
    connection.emitSnapshot(snapshot);
    connection.emit('\x1b[H\x1b[2JTOP\x1b[$rows;${columns - 2}HLOW');
    await tester.pump();
    await _restored(tester, session);
    await tester.pump();

    final lines = _text(session.terminal).split('\n');
    expect(lines.first.trimRight(), 'TOP');
    expect(lines[rows - 1], '${' ' * (columns - 3)}LOW');
    expect(connection.resizes, hasLength(resized));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('a measured cell gives an engine pty its pixel size', () async {
    final transport = FakeShellTransport()..transport = ShellTransport.engine;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    final connection = transport.opened.single;
    final opened = connection.resizes.length;

    session.measuredCell(20, 42);
    session.measuredCell(20, 42);
    expect(connection.resizes.length, opened + 1);
    final [columns, rows] = connection.resizes.last;
    expect(connection.pixels.last, [columns * 20, rows * 42]);
  });

  testWidgets('the view measures its cells and a resize carries the pixels', (
    tester,
  ) async {
    final transport = FakeShellTransport()..transport = ShellTransport.engine;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single;

    await _pumpView(tester, session, const Size(400, 600));
    await _pumpView(tester, session, const Size(600, 600));

    final [columns, rows] = connection.resizes.last;
    final [width, height] = connection.pixels.last;
    expect(width, greaterThan(0));
    expect(height, greaterThan(0));
    expect(width % columns, 0);
    expect(height % rows, 0);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  test('a measured cell leaves a Mosh link alone', () async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _settle();
    final connection = transport.opened.single;
    final opened = connection.resizes.length;

    session.measuredCell(20, 42);
    expect(connection.resizes, hasLength(opened));
  });

  testWidgets(
    'a roaming shell reports stalled and recovered transport health',
    (tester) async {
      final transport = FakeShellTransport()..transport = ShellTransport.mosh;
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);

      session.prompt.landed();
      transport.opened.single.setHealth(ShellConnectionHealth.reconnecting);
      await tester.pump();
      expect(session.state, isA<ShellReconnecting>());
      expect(session.prompt.offersSend, isFalse);

      transport.opened.single.setHealth(ShellConnectionHealth.disconnected);
      await tester.pump();
      expect(session.state, isA<ShellDisconnected>());

      transport.opened.single.setHealth(ShellConnectionHealth.connected);
      await tester.pump();
      expect(session.state, isA<ShellLive>());

      await sessions.close(intent: testIntent(), _pine.id, session);
    },
  );

  testWidgets('a first dial that never lands is waited out too', (
    tester,
  ) async {
    final transport = FakeShellTransport()
      ..refuse = const HostFailure(HostFailureKind.unreachable);
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    expect(session.state, isA<ShellDropped>());

    transport.refuse = null;
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.state, isA<ShellLive>());
    expect(transport.opened, hasLength(1));
    expect(transport.reasons, hasLength(2));
    expect(transport.reasons.first, isA<UserAction>());
    expect(transport.reasons.last, isA<Reconnect>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a terminal whose host is down is marked stale until it is '
      'back', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single;
    connection.setHealth(ShellConnectionHealth.connected);
    await tester.pump();
    expect(session.controlStale, isFalse);

    connection.setControlDown(true);
    await tester.pump();
    expect(session.state, isA<ShellLive>());
    expect(session.controlStale, isTrue);

    connection.setControlDown(false);
    await tester.pump();
    expect(session.controlStale, isFalse);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a reconnect the user asked for that fails says so on the tab, '
      'and the host coming back clears it', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single
      ..setHealth(ShellConnectionHealth.connected)
      ..setControlDown(true)
      ..openRefused = const SocketException('Connection refused');
    await tester.pump();

    await sessions.reconnect(session, UserAction(testIntent()));
    expect(
      session.controlFailure,
      _failure(
        HostFailureKind.unreachable,
        'alex@100.64.0.1:22 · connection refused',
      ),
    );

    connection.setControlDown(false);
    await tester.pump();
    expect(session.controlFailure, isNull);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a revival that gives up says so on the tab, and a reconnect '
      'that holds the host clears it', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single
      ..setHealth(ShellConnectionHealth.connected)
      ..setControlDown(true);
    await tester.pump();
    expect(session.controlFailure, isNull);

    connection.setControlGaveUp(const SocketException('Connection refused'));
    await tester.pump();
    expect(session.state, isA<ShellLive>());
    expect(session.controlStale, isTrue);
    expect(
      session.controlFailure,
      _failure(
        HostFailureKind.unreachable,
        'alex@100.64.0.1:22 · connection refused',
      ),
    );

    await sessions.reconnectControl(session, UserAction(testIntent()));
    connection.setControlDown(false);
    await tester.pump();
    expect(session.controlStale, isFalse);
    expect(session.controlFailure, isNull);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a reconnect that fails on a bug marks the tab and still '
      'throws', (tester) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    transport.opened.single
      ..setControlDown(true)
      ..openRefused = StateError('bug');
    await tester.pump();

    await expectLater(
      sessions.reconnectControl(session, UserAction(testIntent())),
      throwsStateError,
    );
    expect(
      session.controlFailure,
      _failure(HostFailureKind.streamClosed, 'Bad state: bug'),
    );

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a tab opened on a connection of its own redials on one', (
    tester,
  ) async {
    final tabs = InMemoryShellTabRepository();
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport, tabs: tabs);
    final session = sessions.open(
      intent: testIntent(),
      _pine,
      ownConnection: true,
    )!;
    await _pumpDial(tester);
    expect(session.ownConnection, isTrue);
    expect((await tabs.all()).single.ownConnection, isTrue);

    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);
    expect(transport.alone, [true, true]);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a revival that gives up on a changed key says the key changed', (
    tester,
  ) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    transport.opened.single
      ..setControlDown(true)
      ..setControlGaveUp(
        SSHAuthAbortError(
          'Connection closed before authentication',
          SSHHostkeyError('Hostkey verification failed'),
        ),
      );
    await tester.pump();

    expect(session.controlFailure?.kind, HostFailureKind.hostKeyChanged);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a reconnect that dials nothing leaves the failure it had', (
    tester,
  ) async {
    final transport = FakeShellTransport()..transport = ShellTransport.mosh;
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single
      ..setControlDown(true)
      ..setControlGaveUp(const SocketException('Connection refused'));
    await tester.pump();
    final failure = session.controlFailure;
    expect(failure, isNotNull);

    connection.closed = true;
    await sessions.reconnectControl(session, UserAction(testIntent()));
    expect(session.controlFailure, same(failure));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('six waits and then the tab waits, off every clock', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);

    expect(transport.verifiers, hasLength(1 + shellReconnectDelays.length));
    expect(transport.reasons.skip(1), everyElement(isA<Reconnect>()));
    expect(session.state, isA<ShellWaiting>());
    expect((session.state as ShellWaiting).kind, HostFailureKind.unreachable);
    expect(session.state.failure?.kind, HostFailureKind.unreachable);

    await tester.pump(const Duration(minutes: 5));
    await _pumpDial(tester);
    expect(transport.verifiers, hasLength(1 + shellReconnectDelays.length));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a wake dials the same command against the same pane', (
    tester,
  ) async {
    const pane = (session: 'work', pane: '%3');
    const attach = 'herdr attach work %3';
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(
      intent: testIntent(),
      _pine,
      command: attach,
      pane: pane,
    )!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    transport.refuse = null;
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);

    expect(session.state, isA<ShellLive>());
    expect(transport.commands.last, shellMarked(session.mark, command: attach));
    expect(session.pane, pane);
    expect(_text(session.terminal), contains('-- reattached --'));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a wake rehomes a live transport without redialling', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);

    expect(transport.opened, hasLength(1));
    expect(transport.opened.single.rehomes, 1);
    expect(session.state, isA<ShellLive>());
    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a network arriving just after a plain wake still rehomes', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single;

    sessions.wakeAll(AppResumed(testSignal()));
    sessions.wakeAll(NetworkChanged(testSignal()));
    await _pumpDial(tester);
    expect(connection.rehomes, 2);
    expect(connection.networkRehomes, 1);

    await tester.pump(shellRehomeSettle);
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    sessions.wakeAll(NetworkChanged(testSignal()));
    await _pumpDial(tester);
    sessions.wakeAll(NetworkChanged(testSignal()));
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(connection.rehomes, 4);
    expect(connection.networkRehomes, 2);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a tab out of sight past the grace sleeps until the return', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final connection = transport.opened.single;

    sessions.leave(testSignal());
    await tester.pump(const Duration(seconds: 5));
    sessions.returned(AppResumed(testSignal()));
    await tester.pump(const Duration(seconds: 10));
    expect(connection.suspends, 0);

    sessions.leave(testSignal());
    await tester.pump(const Duration(seconds: 10));
    expect(connection.suspends, 1);
    final asked = connection.execs.length;

    sessions
      ..returned(AppResumed(testSignal()))
      ..wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(connection.resumes, 1);
    expect(connection.rehomes, 0);
    expect(connection.execs.length, asked + 1);
    expect(session.state, isA<ShellLive>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a second wake inside a second of the first rehomes nothing', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(transport.opened.single.rehomes, 1);

    await tester.pump(shellRehomeSettle);
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(transport.opened.single.rehomes, 2);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a wake is the first of a fresh schedule, not one dial', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    final spent = transport.verifiers.length;
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);

    expect(transport.verifiers, hasLength(spent + 1));
    expect(session.state, isA<ShellDropped>());
    expect((session.state as ShellDropped).attempt, 2);

    transport.refuse = null;
    await tester.pump(shellReconnectDelays[1]);
    await _pumpDial(tester);
    expect(session.state, isA<ShellLive>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a wait that ran out while the phone slept dials on the wake', (
    tester,
  ) async {
    var clock = DateTime(2026, 9, 24, 8);
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport, now: () => clock);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.refuse = const HostFailure(HostFailureKind.unreachable);
    transport.opened.single.drop();
    await tester.pump();
    for (final delay in shellReconnectDelays.take(5)) {
      clock = clock.add(delay);
      await tester.pump(delay);
      await _pumpDial(tester);
    }
    expect((session.state as ShellDropped).attempt, 6);
    final spent = transport.verifiers.length;

    clock = clock.add(const Duration(minutes: 5));
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    var awake = Duration.zero;
    while (transport.verifiers.length == spent &&
        awake < shellReconnectDelays.last) {
      await tester.pump(const Duration(seconds: 1));
      awake += const Duration(seconds: 1);
    }
    await _pumpDial(tester);

    expect(awake, Duration.zero);
    expect(transport.verifiers, hasLength(spent + 1));
    expect(session.state, isA<ShellWaiting>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a waiting tab on screen dials once its host answers a banner', (
    tester,
  ) async {
    var status = LinkStatus.noRoute;
    final asked = <String>[];
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(
      transport,
      probeHost: (address, port) async {
        asked.add('$address:$port');
        return LinkResult(status);
      },
    );
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    transport.refuse = null;
    final spent = transport.verifiers.length;
    expect(session.state, isA<ShellWaiting>());

    await tester.pump(shellWaitingWatch);
    await _pumpDial(tester);
    expect(asked, ['${_pine.address}:${_pine.port}']);
    expect(transport.verifiers, hasLength(spent));
    expect(session.state, isA<ShellWaiting>());

    status = LinkStatus.up;
    await tester.pump(shellWaitingWatch);
    await _pumpDial(tester);
    expect(transport.verifiers, hasLength(spent + 1));
    expect(session.state, isA<ShellLive>());

    await tester.pump(shellWaitingWatch * 3);
    expect(asked, hasLength(2));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a tab on screen waits no more than five seconds between dials', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    final unshow = sessions.show(_pine.id);

    transport.refuse = const HostFailure(HostFailureKind.unreachable);
    transport.opened.single.drop();
    await tester.pump();
    for (final step in shellReconnectDelays) {
      final spent = transport.verifiers.length;
      final wait = step > shellLookedAtWait ? shellLookedAtWait : step;
      await tester.pump(wait);
      await _pumpDial(tester);
      expect(transport.verifiers, hasLength(spent + 1));
    }
    expect(session.state, isA<ShellWaiting>());

    unshow();
    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a tab coming into view cuts the wait it is on', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.refuse = const HostFailure(HostFailureKind.unreachable);
    transport.opened.single.drop();
    await tester.pump();
    for (final step in shellReconnectDelays.take(4)) {
      await tester.pump(step);
      await _pumpDial(tester);
    }
    final spent = transport.verifiers.length;

    final unshow = sessions.show(_pine.id);
    await tester.pump(shellLookedAtWait);
    await _pumpDial(tester);
    expect(transport.verifiers, hasLength(spent + 1));
    expect(session.state, isA<ShellDropped>());

    unshow();
    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a waiting tab on screen asks at once and then more often', (
    tester,
  ) async {
    final asked = <String>[];
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(
      transport,
      probeHost: (address, port) async {
        asked.add('$address:$port');
        return const LinkResult(LinkStatus.noRoute);
      },
    );
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    await _spend(tester, transport, session);
    expect(asked, isEmpty);

    final unshow = sessions.show(_pine.id);
    await _pumpDial(tester);
    expect(asked, hasLength(1));
    await tester.pump(shellLookedAtWatch);
    await _pumpDial(tester);
    expect(asked, hasLength(2));

    unshow();
    await tester.pump(shellLookedAtWatch);
    await _pumpDial(tester);
    expect(asked, hasLength(3));
    await tester.pump(shellLookedAtWatch);
    await _pumpDial(tester);
    expect(asked, hasLength(3));

    await sessions.close(intent: testIntent(), _pine.id, session);
    await tester.pump(shellWaitingWatch);
  });

  testWidgets('a waiting tab asks nothing while the app is away', (
    tester,
  ) async {
    final asked = <String>[];
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(
      transport,
      probeHost: (address, port) async {
        asked.add('$address:$port');
        return const LinkResult(LinkStatus.up);
      },
    );
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    sessions.leave(testSignal());
    await tester.pump(shellWaitingWatch * 3);
    await _pumpDial(tester);

    expect(asked, isEmpty);
    expect(session.state, isA<ShellWaiting>());

    await sessions.close(intent: testIntent(), _pine.id, session);
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets('a live tab and a tab that failed on an answer are not woken', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final live = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.refuse = const HostFailure(HostFailureKind.hostKeyChanged);
    final refused = sessions.open(intent: testIntent(), _oak)!;
    await _pumpDial(tester);
    transport.refuse = null;
    final dialled = transport.verifiers.length;

    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);

    expect(live.state, isA<ShellLive>());
    expect(refused.state, isA<ShellFailed>());
    expect(transport.verifiers, hasLength(dialled));

    await sessions.close(intent: testIntent(), _pine.id, live);
    await sessions.close(intent: testIntent(), _oak.id, refused);
  });

  testWidgets('a sheet holds every wake until it comes down', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    transport.refuse = null;
    final spent = transport.verifiers.length;

    final release = sessions.hold();
    final second = sessions.hold();
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);

    expect(transport.verifiers, hasLength(spent));
    expect(session.state, isA<ShellWaiting>());

    release();
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(transport.verifiers, hasLength(spent));

    second();
    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(session.state, isA<ShellLive>());

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('STOP on a waiting tab ends it on the words it was showing', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    await _spend(tester, transport, session);
    sessions.stopReconnect(session);
    transport.refuse = null;
    final spent = transport.verifiers.length;

    expect(session.state, isA<ShellFailed>());
    expect((session.state as ShellFailed).kind, HostFailureKind.unreachable);

    sessions.wakeAll(AppResumed(testSignal()));
    await _pumpDial(tester);
    expect(transport.verifiers, hasLength(spent));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a key the host refuses stops the schedule at once', (
    tester,
  ) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.refuse = const HostFailure(HostFailureKind.hostKeyUnverified);
    transport.opened.single.drop();
    await tester.pump();
    await tester.pump(shellReconnectDelays.first);
    await _pumpDial(tester);

    expect(session.state, isA<ShellFailed>());
    expect(
      (session.state as ShellFailed).kind,
      HostFailureKind.hostKeyUnverified,
    );

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  group('a passphrase the host asks for', () {
    const id = '0123456789abcdef';
    String osc(Map<String, Object?> payload) =>
        '\x1b]7771;pin;$id;${base64Encode(utf8.encode(jsonEncode(payload)))}\x07';

    test(
      'a request becomes the tab\'s, and done for its id clears it',
      () async {
        final transport = FakeShellTransport();
        final sessions = fakeShellSessions(transport);
        final session = sessions.open(intent: testIntent(), _pine)!;
        await _settle();
        final connection = transport.opened.single;
        var told = 0;
        session.addListener(() => told++);

        connection.emit(
          osc({
            'mode': 'pin',
            'desc': 'Please enter the passphrase\n  SHA256:abc',
            'prompt': 'Passphrase:',
            'error': 'Bad Passphrase (try 2 of 3)',
          }),
        );
        await _settle();
        final request = session.pin!;
        expect(request.id, id);
        expect(request.desc, 'Please enter the passphrase\n  SHA256:abc');
        expect(request.promptLabel, 'PASSPHRASE');
        expect(request.error, 'Bad Passphrase (try 2 of 3)');
        expect(request.okLabel, 'UNLOCK');
        expect(request.cancelLabel, 'CANCEL');
        expect(told, 1);
        expect(_text(session.terminal), isNot(contains('7771')));

        connection.emit('\x1b]7771;done;fedcba9876543210\x07');
        await _settle();
        expect(session.pin, isNotNull);

        connection.emit('\x1b]7771;done;$id\x07');
        await _settle();
        expect(session.pin, isNull);
        expect(told, 2);

        await sessions.close(intent: testIntent(), _pine.id, session);
      },
    );

    test('a confirm carries the agent\'s own labels', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      transport.opened.single.emit(
        osc({
          'mode': 'confirm',
          'desc': 'Really?',
          'ok': '_Yes',
          'cancel': '_No',
        }),
      );
      await _settle();
      expect(session.pin!.okLabel, 'YES');
      expect(session.pin!.cancelLabel, 'NO');
      expect(session.pin!.promptLabel, 'PASSPHRASE');

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test(
      'a shell that comes up marks its pty, then asks what is open',
      () async {
        final transport = FakeShellTransport();
        final sessions = fakeShellSessions(transport);
        final session = sessions.open(intent: testIntent(), _pine)!;
        await _settle();

        final execs = transport.opened.single.execs;
        expect(execs.map((exec) => exec.command), [
          pinentryMarkCommand(session.tab),
          pinentryOpenCommand(),
        ]);
        expect(execs.map((exec) => exec.stdin), everyElement(isNull));

        await sessions.close(intent: testIntent(), _pine.id, session);
      },
    );

    test('a request already open is found as the tab comes up', () async {
      final transport = FakeShellTransport();
      final payload = base64Encode(
        utf8.encode(jsonEncode({'mode': 'pin', 'desc': 'the key'})),
      );
      transport.opening = (connection) =>
          connection.answerWith('$id $payload\n');
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      await _settle();

      expect(session.pin?.id, id);
      expect(session.pin?.desc, 'the key');

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a bell asks the host what is open and takes the answer', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;
      final payload = base64Encode(
        utf8.encode(jsonEncode({'mode': 'pin', 'desc': 'the key'})),
      );
      connection.answerWith('../x $payload\n$id $payload\n');

      connection.emit('\x07');
      await _settle();
      await _settle();

      expect(connection.execs.last.command, pinentryOpenCommand());
      expect(connection.execs.last.stdin, isNull);
      expect(session.pin?.id, id);
      expect(session.pin?.desc, 'the key');

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a bell with nothing open withdraws the request', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      expect(session.pin, isNotNull);

      connection.emit('\x07');
      await _settle();
      await _settle();
      expect(session.pin, isNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test(
      'bells that land while the host is asked fold into one more',
      () async {
        final transport = FakeShellTransport();
        final sessions = fakeShellSessions(transport);
        final session = sessions.open(intent: testIntent(), _pine)!;
        await _settle();
        final connection = transport.opened.single;
        final quiet = connection.execs
            .where((exec) => exec.command == pinentryOpenCommand())
            .length;

        connection.emit('\x07\x07\x07\x07');
        await _settle();
        await _settle();
        await _settle();

        final asks = connection.execs
            .where((exec) => exec.command == pinentryOpenCommand())
            .length;
        expect(asks - quiet, 2);

        await sessions.close(intent: testIntent(), _pine.id, session);
      },
    );

    test(
      'a bell that lands while a failing ask is out is still asked',
      () async {
        final transport = FakeShellTransport();
        final sessions = fakeShellSessions(transport);
        final session = sessions.open(intent: testIntent(), _pine)!;
        await _settle();
        final connection = transport.opened.single;
        final payload = base64Encode(
          utf8.encode(jsonEncode({'mode': 'pin', 'desc': 'the key'})),
        );
        var asked = 0;
        connection.answer = (_, _) => ExecResult(
          exitCode: asked++ == 0 ? 1 : 0,
          stdout: Uint8List.fromList(utf8.encode('$id $payload\n')),
          stderr: Uint8List(0),
        );
        final held = connection.holdExec = Completer<void>();

        connection.emit('\x07');
        await _settle();
        connection.emit('\x07');
        await _settle();
        held.complete();
        await _settle();
        await _settle();

        expect(asked, 2);
        expect(session.pin?.id, id);

        await sessions.close(intent: testIntent(), _pine.id, session);
      },
    );

    test('a shell that comes up out of sight asks on the return', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(
        transport,
        sleepGrace: const Duration(milliseconds: 10),
      );
      sessions.leave(testSignal());
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      expect(connection.execs.map((exec) => exec.command), [
        pinentryMarkCommand(session.tab),
      ]);
      expect(connection.suspends, 1);

      sessions.returned(AppResumed(testSignal()));
      await _settle();
      expect(connection.resumes, 1);
      expect(connection.execs.last.command, pinentryOpenCommand());

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a tab holding a request does not ask while asleep', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(
        transport,
        sleepGrace: const Duration(milliseconds: 20),
        pinRecheck: const Duration(milliseconds: 10),
      );
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;
      final payload = base64Encode(
        utf8.encode(jsonEncode({'mode': 'pin', 'desc': 'the key'})),
      );
      int asks() => connection.execs
          .where((exec) => exec.command == pinentryOpenCommand())
          .length;
      connection.answerWith('$id $payload\n');
      connection.emit('\x07');
      await _settle();
      expect(session.pin?.id, id);

      sessions.leave(testSignal());
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final asleep = asks();
      connection.emit('\x07');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(asks(), asleep);

      sessions.returned(AppResumed(testSignal()));
      await _settle();
      expect(asks(), greaterThan(asleep));

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a tab holding a request asks again until it is gone', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(
        transport,
        pinRecheck: const Duration(milliseconds: 10),
      );
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;
      final payload = base64Encode(
        utf8.encode(jsonEncode({'mode': 'pin', 'desc': 'the key'})),
      );
      int asks() => connection.execs
          .where((exec) => exec.command == pinentryOpenCommand())
          .length;

      final quiet = asks();
      connection.answerWith('$id $payload\n');
      connection.emit('\x07');
      await _settle();
      await _settle();
      expect(session.pin?.id, id);
      expect(asks(), quiet + 1);

      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(asks(), greaterThan(1));
      expect(session.pin?.id, id);

      connection.answerWith('');
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(session.pin, isNull);
      final settled = asks();
      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(asks(), settled);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer settles the request on every tab of the host', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connections = transport.opened;
      connections[0].emit(osc({'mode': 'pin'}));
      connections[1].emit(osc({'mode': 'pin'}));
      await _settle();
      expect(first.pin?.id, id);
      expect(second.pin?.id, id);

      await sessions
          .pinsFor(first.host.id)
          .answer(first, 'hunter2', testIntent());
      expect(first.pin, isNull);
      expect(second.pin, isNull);
      expect(
        connections[1].execs.map((exec) => exec.command),
        isNot(contains(pinentryAnswerCommand(id))),
      );

      await sessions.close(intent: testIntent(), _pine.id, first);
      await sessions.close(intent: testIntent(), _pine.id, second);
    });

    test('an answer goes down the fifo on stdin, never on the line', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      await sessions
          .pinsFor(session.host.id)
          .answer(session, 'hunter2', testIntent());

      expect(session.pin, isNull);
      final answer = connection.execs.last;
      expect(answer.command, pinentryAnswerCommand(id));
      expect(answer.command, isNot(contains('hunter2')));
      expect(utf8.decode(answer.stdin!), 'hunter2\n');

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a cancel is the bare newline', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      await sessions
          .pinsFor(session.host.id)
          .answer(session, null, testIntent());

      expect(session.pin, isNull);
      expect(connection.execs.last.command, pinentryAnswerCommand(id));
      expect(connection.execs.last.stdin, [0x0a]);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a swiped request stays aside for the host until reopened', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened.single.emit(osc({'mode': 'pin'}));
      await _settle();
      final pins = sessions.pinsFor(_pine.id);
      expect(pins.current?.request.id, id);

      pins.dismiss(session.pin!);
      expect(sessions.pinsFor(_pine.id).current, isNull);
      expect(sessions.pinsFor(_pine.id).dismissed?.id, id);

      pins.reopen();
      expect(pins.current?.session, same(session));
      expect(pins.dismissed, isNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test(
      'an id that is not hex is no request, and nothing runs for it',
      () async {
        final transport = FakeShellTransport();
        final sessions = fakeShellSessions(transport);
        final session = sessions.open(intent: testIntent(), _pine)!;
        await _settle();
        final connection = transport.opened.single;

        final payload = base64Encode(utf8.encode(jsonEncode({'mode': 'pin'})));
        connection.emit('\x1b]7771;pin;../x;$payload\x07');
        connection.emit('\x1b]7771;pin;$id;not base64!\x07');
        connection.emit('\x1b]7771;pin;$id\x07');
        await _settle();
        expect(session.pin, isNull);

        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent());
        expect(connection.execs.map((exec) => exec.command), [
          pinentryMarkCommand(session.tab),
          pinentryOpenCommand(),
        ]);

        await sessions.close(intent: testIntent(), _pine.id, session);
      },
    );

    testWidgets('a shell that comes back marks again and forgets the request', (
      tester,
    ) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      transport.opened.single.emit(osc({'mode': 'pin'}));
      await _pumpDial(tester);
      expect(session.pin, isNotNull);

      transport.opened.single.drop();
      await tester.pump();
      expect(session.pin, isNull);

      await tester.pump(shellReconnectDelays.first);
      await _pumpDial(tester);
      expect(session.state, isA<ShellLive>());
      expect(transport.opened, hasLength(2));
      expect(transport.opened.last.execs.map((exec) => exec.command), [
        pinentryMarkCommand(session.tab),
        pinentryOpenCommand(),
      ]);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a shell that exits takes its request with it', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      expect(session.pin, isNotNull);
      connection.exit(0);
      await _settle();
      expect(session.pin, isNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an ask that keeps standing past its window may be over', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(
        transport,
        notifier: shade,
        pinRecheck: const Duration(milliseconds: 10),
        pinStale: const Duration(milliseconds: 40),
      );
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;
      final payload = base64Encode(
        utf8.encode(jsonEncode({'mode': 'pin', 'desc': 'the key'})),
      );

      connection.answerWith('$id $payload\n');
      connection.emit('\x07');
      await _settle();
      await _settle();
      expect(session.pin?.id, id);
      expect(session.pin?.stale, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.pin?.id, id);
      expect(session.pin?.stale, isTrue);
      expect(shade.events, ['up h1 PINE · the key']);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer the host had already taken down is expired', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      connection.answer = (command, _) => ExecResult(
        exitCode: command == pinentryAnswerCommand(id) ? 1 : 0,
        stdout: Uint8List(0),
        stderr: Uint8List(0),
      );

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.expired,
      );
      expect(session.pin, isNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer the fifo took is sent', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      connection.answer = (command, _) => ExecResult(
        exitCode: 0,
        stdout: Uint8List.fromList(
          utf8.encode(
            command == pinentryAnswerCommand(id) ? '$pinentryAnswered\n' : '',
          ),
        ),
        stderr: Uint8List(0),
      );

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.sent,
      );

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer a host exits 0 for without landing is expired', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.expired,
      );
      expect(session.pin, isNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer that reaches a fifo nobody reads is expired', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(
        transport,
        pinAnswerWait: const Duration(milliseconds: 20),
      );
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      // The pinentry died without taking its fifo down, so the guard passes and the write
      // waits for a reader that is never coming.
      connection.wedged = true;

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.expired,
      );
      expect(session.pin, isNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer the link swallowed is lost', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      connection.answer = (command, _) {
        if (command == pinentryAnswerCommand(id)) {
          throw const SocketException('link lost');
        }
        return ExecResult(
          exitCode: 0,
          stdout: Uint8List(0),
          stderr: Uint8List(0),
        );
      };

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.lost,
      );

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer whose dial failed is lost and keeps the request', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      connection.openRefused = const SocketException('Connection refused');

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.lost,
      );
      expect(session.pin, isNotNull);

      connection.openRefused = null;
      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('an answer whose channel never opened is lost and keeps the '
        'request', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final connection = transport.opened.single;

      connection.emit(osc({'mode': 'pin'}));
      await _settle();
      connection.answer = (command, _) {
        if (command == pinentryAnswerCommand(id)) {
          throw ChannelOpenTimeout(const Duration(seconds: 5));
        }
        return ExecResult(
          exitCode: 0,
          stdout: Uint8List(0),
          stderr: Uint8List(0),
        );
      };

      expect(
        await sessions
            .pinsFor(session.host.id)
            .answer(session, 'hunter2', testIntent()),
        PinAnswer.lost,
      );
      expect(session.pin, isNotNull);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });
  });

  testWidgets('a shell the user exited is not reconnected', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.exit(0);
    await _pumpDial(tester);
    await tester.pump(const Duration(minutes: 1));

    expect(session.state, isA<ShellExited>());
    expect(transport.opened, hasLength(1));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('STOP parks the session where the schedule was', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop();
    await tester.pump();
    sessions.arm(session, {StickyModifier.ctrl}, locked: true);
    sessions.stopReconnect(session);
    await tester.pump(const Duration(minutes: 1));

    expect(session.state, isA<ShellFailed>());
    expect(session.sticky, isEmpty);
    expect(session.stickyLocked, isFalse);
    expect(transport.opened, hasLength(1));

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('a dead shell drops a latched modifier', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);
    sessions.arm(session, {StickyModifier.alt}, locked: true);

    transport.opened.single.exit(130);
    await _pumpDial(tester);

    expect(session.state, isA<ShellExited>());
    expect(session.sticky, isEmpty);
    expect(session.stickyLocked, isFalse);

    await sessions.close(intent: testIntent(), _pine.id, session);
  });

  testWidgets('closing the tab takes the schedule with it', (tester) async {
    final transport = FakeShellTransport();
    final sessions = fakeShellSessions(transport);
    final session = sessions.open(intent: testIntent(), _pine)!;
    await _pumpDial(tester);

    transport.opened.single.drop();
    await tester.pump();
    await sessions.close(intent: testIntent(), _pine.id, session);
    await tester.pump(const Duration(minutes: 1));

    expect(transport.opened, hasLength(1));
  });

  group('tabs that outlive the process', () {
    Future<List<Host>> hosts() async => [_pine, _oak];

    test('an open tab is written down and a closed one is taken out', () async {
      final tabs = InMemoryShellTabRepository();
      final sessions = fakeShellSessions(FakeShellTransport(), tabs: tabs);

      sessions.open(intent: testIntent(), _pine);
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      expect((await tabs.all()).map((tab) => tab.number), [1, 2]);

      await sessions.close(intent: testIntent(), _pine.id, second);
      await _settle();
      expect((await tabs.all()).map((tab) => tab.number), [1]);
    });

    test('the table follows the tab the user is looking at', () async {
      final tabs = InMemoryShellTabRepository();
      final sessions = fakeShellSessions(FakeShellTransport(), tabs: tabs);

      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      expect((await tabs.all()).map((tab) => [tab.number, tab.active]), [
        [1, false],
        [2, true],
      ]);

      sessions.activate(_pine.id, first);
      await _settle();
      expect((await tabs.all()).map((tab) => [tab.number, tab.active]), [
        [1, true],
        [2, false],
      ]);

      await sessions.close(intent: testIntent(), _pine.id, first);
      await _settle();
      expect((await tabs.all()).single.active, isTrue);
      expect(second.number, 2);
    });

    test('a killed app comes back on the tabs it had', () async {
      final tabs = InMemoryShellTabRepository();
      final before = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      before.open(intent: testIntent(), _pine);
      before.open(intent: testIntent(), _pine);
      before.open(intent: testIntent(), _oak);
      before.activate(_pine.id, before.forHost(_pine.id).first);
      await _settle();

      final transport = FakeShellTransport();
      final after = fakeShellSessions(transport, tabs: tabs);
      expect(await after.restore(hosts, AppResumed(testSignal())), 3);

      expect(after.forHost(_pine.id).map((session) => session.number), [1, 2]);
      expect(after.forHost(_oak.id).map((session) => session.number), [1]);
      await _settle();
      expect(transport.opened, hasLength(3));
      expect(
        _text(after.forHost(_pine.id).first.terminal),
        contains('-- reconnected --'),
      );
      expect(after.activeFor(_pine.id)!.number, 1);
    });

    test('a tab of its own comes back on a connection of its own', () async {
      final tabs = InMemoryShellTabRepository();
      final before = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      before.open(intent: testIntent(), _pine);
      before.open(intent: testIntent(), _pine, ownConnection: true);
      await _settle();

      final transport = FakeShellTransport();
      final after = fakeShellSessions(transport, tabs: tabs);
      await after.restore(hosts, AppResumed(testSignal()));
      await _settle();

      expect(after.forHost(_pine.id).map((session) => session.ownConnection), [
        false,
        true,
      ]);
      expect(transport.alone, [false, true]);
    });

    test('moved tabs and groups come back where they were put', () async {
      final tabs = InMemoryShellTabRepository();
      final before = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      before.open(intent: testIntent(), _pine);
      before.open(intent: testIntent(), _oak);
      before.open(intent: testIntent(), _oak);
      before.open(intent: testIntent(), _oak);
      before.moveTab(_oak.id, 0, 2);
      before.moveGroup(1, 0);
      await _settle();
      before.open(intent: testIntent(), _oak);
      before.open(intent: testIntent(), _pine);
      await _settle();

      final after = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      await after.restore(hosts, AppResumed(testSignal()));

      expect(
        [for (final (host, _) in after.openHosts) host.id],
        [_oak.id, _pine.id],
      );
      expect(after.forHost(_oak.id).map((session) => session.number), [
        2,
        3,
        1,
        4,
      ]);
      expect(after.forHost(_pine.id).map((session) => session.number), [1, 2]);
      await _settle();
    });

    test('numbering carries on past the tabs that came back', () async {
      final tabs = InMemoryShellTabRepository();
      final before = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      before.open(intent: testIntent(), _pine);
      final second = before.open(intent: testIntent(), _pine)!;
      before.open(intent: testIntent(), _pine);
      await _settle();
      await before.close(intent: testIntent(), _pine.id, second);
      await _settle();

      final after = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      await after.restore(hosts, AppResumed(testSignal()));

      expect(after.open(intent: testIntent(), _pine)!.number, 4);
      await _settle();
    });

    test('a tab on a host that was deleted is dropped, not dialled', () async {
      final tabs = InMemoryShellTabRepository();
      await tabs.open('gone', 1);
      await tabs.open(_pine.id, 1);

      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      expect(await sessions.restore(hosts, AppResumed(testSignal())), 1);
      await _settle();

      expect(sessions.forHost('gone'), isEmpty);
      expect(transport.opened, hasLength(1));
      expect((await tabs.all()).map((tab) => tab.hostId), [_pine.id]);
    });

    test('restore runs once however often it is called', () async {
      final tabs = InMemoryShellTabRepository();
      await tabs.open(_pine.id, 1);

      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      expect(await sessions.restore(hosts, AppResumed(testSignal())), 1);
      expect(await sessions.restore(hosts, AppResumed(testSignal())), 0);
      await _settle();

      expect(sessions.forHost(_pine.id), hasLength(1));
      expect(transport.opened, hasLength(1));
    });

    test('leaving saves each screen and a killed app draws it again', () async {
      final tabs = InMemoryShellTabRepository();
      final snapshots = InMemoryShellSnapshotStore();
      final transport = FakeShellTransport();
      final before = fakeShellSessions(
        transport,
        tabs: tabs,
        snapshots: snapshots,
      );
      before.open(intent: testIntent(), _pine);
      await _settle();
      transport.opened.single.emit('build finished\r\n');
      await _settle();
      before.leave(testSignal());
      await _settle();
      expect(snapshots.snapshots.keys, [(_pine.id, 1)]);

      final after = fakeShellSessions(
        FakeShellTransport(),
        tabs: tabs,
        snapshots: snapshots,
      );
      await after.restore(hosts, AppResumed(testSignal()));
      await after.forHost(_pine.id).single.terminal.restored;
      await _settle();

      final text = _text(after.forHost(_pine.id).single.terminal);
      expect(text, contains('build finished'));
      expect(
        text.indexOf('build finished'),
        lessThan(text.indexOf('-- reconnected --')),
      );
    });

    test('output while away is saved once it rests', () async {
      final snapshots = InMemoryShellSnapshotStore();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(
        transport,
        snapshots: snapshots,
        snapshotQuiet: const Duration(milliseconds: 10),
      );
      sessions.open(intent: testIntent(), _pine);
      await _settle();
      sessions.leave(testSignal());
      await _settle();
      final left = snapshots.snapshots[(_pine.id, 1)];

      transport.opened.single.emit('tests passed\r\n');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final rested = snapshots.snapshots[(_pine.id, 1)];
      expect(rested, isNot(same(left)));

      sessions.returned(AppResumed(testSignal()));
      transport.opened.single.emit('back on screen\r\n');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(snapshots.snapshots[(_pine.id, 1)], same(rested));
    });

    test('closing a tab drops its screen', () async {
      final snapshots = InMemoryShellSnapshotStore();
      final sessions = fakeShellSessions(
        FakeShellTransport(),
        snapshots: snapshots,
      );
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      sessions.leave(testSignal());
      await _settle();
      expect(snapshots.snapshots, isNotEmpty);

      await sessions.close(intent: testIntent(), _pine.id, session);
      await _settle();
      expect(snapshots.snapshots, isEmpty);
    });

    test(
      'a screen that does not read back opens blank and is dropped',
      () async {
        final tabs = InMemoryShellTabRepository();
        await tabs.open(_pine.id, 1);
        final snapshots = InMemoryShellSnapshotStore()
          ..snapshots[(_pine.id, 1)] = Uint8List.fromList([1, 2, 3])
          ..snapshots[(_pine.id, 7)] = Uint8List.fromList([4, 5, 6]);

        final sessions = fakeShellSessions(
          FakeShellTransport(),
          tabs: tabs,
          snapshots: snapshots,
        );
        expect(await sessions.restore(hosts, AppResumed(testSignal())), 1);
        await _settle();

        expect(sessions.forHost(_pine.id).single.terminal, isNotNull);
        expect(snapshots.snapshots, isEmpty);
      },
    );

    test('a restored tab dials unattended', () async {
      final tabs = InMemoryShellTabRepository();
      await tabs.open(_pine.id, 1);

      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      await sessions.restore(hosts, AppResumed(testSignal()));
      await _settle();

      expect(transport.verifiers.single!.prompt, isNull);
    });

    test('agent panes do not claim a second remote multiplexer', () async {
      const pane = (session: 'work', pane: '%3');
      final tabs = InMemoryShellTabRepository();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);

      final session = sessions.open(
        intent: testIntent(),
        _pine,
        command: 'herdr agent attach work %3',
        pane: pane,
      )!;
      await _settle();

      expect(session.remoteSession, isNotNull);
      expect(transport.tabSessions.single, session.remoteSession);
      final row = (await tabs.all()).single;
      expect(row.remoteSession, session.remoteSession);
      expect(row.herdrSession, pane.session);
      expect(row.herdrPane, pane.pane);
    });

    test('a remote identity is stored before its first dial', () async {
      final tabs = _DelayedShellTabs();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      expect(tabs.started, isTrue);
      expect(transport.opened, isEmpty);

      tabs.release.complete();
      await _settle();
      await _settle();

      expect(transport.opened, hasLength(1));
      expect((await tabs.all()).single.remoteSession, session.remoteSession);
    });

    test('a killed app reattaches the exact Herdr pane', () async {
      const pane = (session: 'work', pane: 'w2a:p3');
      final tabs = InMemoryShellTabRepository();
      final before = fakeShellSessions(FakeShellTransport(), tabs: tabs);
      before.open(
        intent: testIntent(),
        _pine,
        command: HerdrCommands.attach(pane),
        pane: pane,
      );
      await _settle();

      final transport = FakeShellTransport();
      final after = fakeShellSessions(transport, tabs: tabs);
      expect(await after.restore(hosts, AppResumed(testSignal())), 1);
      await _settle();

      final restored = after.forHost(_pine.id).single;
      expect(restored.pane, pane);
      expect(restored.command, HerdrCommands.attach(pane));
      expect(after.holding(_pine.id, pane), same(restored));
      expect(
        transport.commands.single,
        shellMarked(restored.mark, command: HerdrCommands.attach(pane)),
      );
      expect(_text(restored.terminal), contains('-- session restored --'));
    });

    test('a killed app reruns the tmux or herdr start it had', () async {
      final tabs = InMemoryShellTabRepository();
      await tabs.open(_pine.id, 1, launch: 'tmux:tests-restore');
      await tabs.open(_pine.id, 2, launch: 'herdr:work');
      await tabs.open(_pine.id, 3, launch: 'herdr:default');

      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      expect(await sessions.restore(hosts, AppResumed(testSignal())), 3);
      await _settle();

      final restored = sessions.forHost(_pine.id);
      expect(restored.map((session) => session.command), [
        "exec tmux new-session -A -s 'tests-restore'",
        "exec herdr --session 'work'",
        'exec herdr',
      ]);
      expect(transport.commands, [
        for (final session in restored)
          shellMarked(session.mark, command: session.command),
      ]);
      expect((await tabs.all()).map((tab) => tab.launch), [
        'tmux:tests-restore',
        'herdr:work',
        'herdr:default',
      ]);
    });

    testWidgets('a restored tmux tab redials into the same session', (
      tester,
    ) async {
      final tabs = InMemoryShellTabRepository();
      await tabs.open(_pine.id, 1, launch: 'tmux:tests-restore');

      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      await sessions.restore(hosts, AppResumed(testSignal()));
      await _pumpDial(tester);
      final session = sessions.forHost(_pine.id).single;

      transport.opened.single.drop();
      await tester.pump();
      await tester.pump(shellReconnectDelays.first);
      await _pumpDial(tester);

      expect(session.state, isA<ShellLive>());
      expect(transport.commands, hasLength(2));
      expect(
        transport.commands.last,
        shellMarked(
          session.mark,
          command: "exec tmux new-session -A -s 'tests-restore'",
        ),
      );

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a tab cannot partially name a Herdr pane', () async {
      final tabs = InMemoryShellTabRepository();

      await expectLater(
        tabs.open(_pine.id, 1, herdrSession: 'work'),
        throwsArgumentError,
      );
    });

    test('a close kills its remote shell before forgetting the row', () async {
      final tabs = InMemoryShellTabRepository();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      await sessions.close(intent: testIntent(), _pine.id, session);

      expect(transport.opened.single.terminated, [session.remoteSession!]);
      expect(await tabs.all(), isEmpty);
      expect(await tabs.retired(_pine.id), isEmpty);
    });

    test('a failed close is reaped through the next host connection', () async {
      final tabs = InMemoryShellTabRepository();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, tabs: tabs);
      final first = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened.single.terminateRemoteResult = false;

      await sessions.close(intent: testIntent(), _pine.id, first);

      expect(await tabs.all(), isEmpty);
      expect(
        (await tabs.retired(_pine.id)).single.remoteSession,
        first.remoteSession,
      );

      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      await _settle();

      expect(transport.opened.last.terminated, contains(first.remoteSession!));
      expect(await tabs.retired(_pine.id), isEmpty);

      await sessions.close(intent: testIntent(), _pine.id, second);
    });
  });

  group('a session lets go of what it owns', () {
    /// A listenable that has been disposed refuses a new listener, which is the only thing
    /// one says about itself from the outside.
    void expectDisposed(Listenable notifier, String what) {
      expect(
        () => notifier.addListener(() {}),
        throwsFlutterError,
        reason: '$what should be disposed',
      );
    }

    void expectAlive(Listenable notifier, String what) {
      void listener() {}
      expect(
        () => notifier
          ..addListener(listener)
          ..removeListener(listener),
        returnsNormally,
        reason: '$what should still be alive',
      );
    }

    testWidgets('closing a tab disposes its controllers once the frame has '
        'run', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);

      await sessions.close(intent: testIntent(), _pine.id, session);
      expectAlive(session.terminal, 'the terminal');

      await tester.pump();
      expectDisposed(session.terminal, 'the terminal');
      expectDisposed(session.focusNode, 'the focus node');
      expectDisposed(session.scrollController, 'the scroll controller');
    });

    testWidgets('closing one tab leaves another tab alone', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);

      await sessions.close(intent: testIntent(), _pine.id, first);
      await tester.pump();

      expectDisposed(first.terminal, "the closed tab's controller");
      expectAlive(second.terminal, "the open tab's controller");
      expectAlive(second.focusNode, "the open tab's focus node");
      expectAlive(second.scrollController, "the open tab's scroll controller");
    });

    testWidgets('a shell that exits clean disposes its own', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);

      transport.opened.single.exit(shellCleanExit);
      await _pumpDial(tester);
      await tester.pump();

      expect(sessions.forHost(_pine.id), isEmpty);
      expectDisposed(session.terminal, "the exited tab's controller");
      expectDisposed(session.scrollController, "the exited tab's scroll");
    });

    testWidgets('the view drawing the closed tab detaches without raising', (
      tester,
    ) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);

      await tester.pumpWidget(
        ProviderScope(
          retry: noRetry,
          overrides: [
            shellSessionsProvider.overrideWithValue(sessions),
            noWorkspaces,
          ],
          child: MaterialApp(
            theme: testTheme,
            home: HostShellRoute(host: _pine, intent: testIntent()),
          ),
        ),
      );
      await tester.pump();
      final first = sessions.forHost(_pine.id).single;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      await tester.pump();

      await sessions.close(intent: testIntent(), _pine.id, second);
      await tester.pump();
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(sessions.forHost(_pine.id), [first]);
    });

    test('retiring twice is a no-op', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();

      session.dispose();
      expect(session.dispose, returnsNormally);
    });
  });

  group('a dial holds a claim on its tab', () {
    testWidgets('a tab closed while a reconnect shuts the old shell down '
        'opens no new one', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      expect(session.state, isA<ShellLive>());

      transport.opened.single.drop();
      await tester.pump();
      expect(session.state, isA<ShellDropped>());

      final hold = Completer<void>();
      transport.opened.single.hold = hold;
      await tester.pump(shellReconnectDelays.first);
      final dials = transport.sizes.length;
      unawaited(sessions.close(intent: testIntent(), _pine.id, session));
      await _pumpDial(tester);
      hold.complete();
      await _pumpDial(tester);

      expect(transport.sizes, hasLength(dials));
      expect(session.state, isNot(isA<ShellLive>()));
      expect(sessions.forHost(_pine.id), isEmpty);
    });

    testWidgets('a dial that lands after the tab was closed closes what it '
        'opened', (tester) async {
      final transport = FakeShellTransport()..stall = true;
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      expect(session.state, isA<ShellConnecting>());

      await sessions.close(intent: testIntent(), _pine.id, session);
      transport.land();
      await _pumpDial(tester);

      expect(transport.opened.single.closed, isTrue);
      expect(session.state, isNot(isA<ShellLive>()));
      expect(session.connection, isNull);
    });

    testWidgets('a tab closed during the wait leaves the schedule dead', (
      tester,
    ) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);

      transport.opened.single.drop();
      await tester.pump();
      expect(session.state, isA<ShellDropped>());

      await sessions.close(intent: testIntent(), _pine.id, session);
      final dials = transport.sizes.length;
      await tester.pump(shellReconnectDelays.first);
      await _pumpDial(tester);

      expect(transport.sizes, hasLength(dials));
    });
  });

  group('a change reaches the tab it happened to', () {
    ({int Function() store, int Function() session}) counts(
      ShellSessions sessions,
      ShellSession session,
    ) {
      var storeSaid = 0;
      var sessionSaid = 0;
      sessions.addListener(() => storeSaid++);
      session.addListener(() => sessionSaid++);
      return (store: () => storeSaid, session: () => sessionSaid);
    }

    test('arming a modifier and spending it leave the store silent', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      final said = counts(sessions, session);

      sessions.arm(session, {StickyModifier.ctrl}, repeat: 2);
      sessions.send(session, Uint8List.fromList([4]));
      sessions.send(session, Uint8List.fromList([4]));

      expect(said.session(), 3);
      expect(said.store(), 0);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    testWidgets('a state tells the session and not the list', (tester) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);
      final said = counts(sessions, session);

      transport.opened.single.drop();
      await tester.pump();
      expect(session.state, isA<ShellDropped>());

      expect(said.session(), greaterThan(0));
      expect(said.store(), 0);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('a title tells the tab that named itself', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      var otherSaid = 0;
      second.addListener(() => otherSaid++);
      final said = counts(sessions, first);

      transport.opened.first.emit('\x1b]0;htop\x07');
      await _settle();

      expect(first.title, 'htop');
      expect(said.session(), greaterThan(0));
      expect(said.store(), 0);
      expect(otherSaid, 0);

      await sessions.close(intent: testIntent(), _pine.id, first);
      await sessions.close(intent: testIntent(), _pine.id, second);
    });

    test('opening, closing and activating tell the store', () async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      var storeSaid = 0;
      sessions.addListener(() => storeSaid++);

      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      expect(storeSaid, 1);

      sessions.activate(_pine.id, session);
      expect(storeSaid, 2);

      await sessions.close(intent: testIntent(), _pine.id, session);
      expect(storeSaid, 3);
    });

    testWidgets('a change announced after retiring reaches nobody', (
      tester,
    ) async {
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _pumpDial(tester);

      await sessions.close(intent: testIntent(), _pine.id, session);
      await tester.pump();

      expect(session.changed, returnsNormally);
    });
  });
  group('the shade is told', () {
    const id = '0123456789abcdef';
    String request({
      String requestId = id,
      String desc = 'the key',
      String prompt = '',
    }) {
      final payload = base64Encode(
        utf8.encode(
          jsonEncode({'mode': 'pin', 'desc': desc, 'prompt': prompt}),
        ),
      );
      return '\x1b]7771;pin;$requestId;$payload\x07';
    }

    test('once per host, naming the host and the key', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, notifier: shade);
      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened[0].emit(request());
      transport.opened[1].emit(request());
      await _settle();

      expect(shade.events, ['up h1 PINE · the key']);

      await sessions.close(intent: testIntent(), _pine.id, first);
      await sessions.close(intent: testIntent(), _pine.id, second);
    });

    test('down once the last tab of the host lets go', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, notifier: shade);
      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened[0].emit(request());
      transport.opened[1].emit(request());
      await _settle();

      transport.opened[0].emit('\x1b]7771;done;$id\x07');
      await _settle();
      expect(shade.events, hasLength(1));

      transport.opened[1].emit('\x1b]7771;done;$id\x07');
      await _settle();
      expect(shade.events, ['up h1 PINE · the key', 'down h1']);

      await sessions.close(intent: testIntent(), _pine.id, first);
      await sessions.close(intent: testIntent(), _pine.id, second);
    });

    test('down on the answer, whichever tab gives it', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, notifier: shade);
      final first = sessions.open(intent: testIntent(), _pine)!;
      final second = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened[0].emit(request());
      transport.opened[1].emit(request());
      await _settle();

      await sessions
          .pinsFor(second.host.id)
          .answer(second, 'hunter2', testIntent());
      expect(shade.events, ['up h1 PINE · the key', 'down h1']);

      await sessions.close(intent: testIntent(), _pine.id, first);
      await sessions.close(intent: testIntent(), _pine.id, second);
    });

    test('down when the tab holding it closes', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, notifier: shade);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened.single.emit(request());
      await _settle();

      await sessions.close(intent: testIntent(), _pine.id, session);
      expect(shade.events, ['up h1 PINE · the key', 'down h1']);
    });

    test('another request replaces it in place', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, notifier: shade);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened.single.emit(request());
      transport.opened.single.emit(
        request(requestId: 'fedcba9876543210', desc: 'the other key'),
      );
      await _settle();

      expect(shade.events, [
        'up h1 PINE · the key',
        'up h1 PINE · the other key',
      ]);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });

    test('the prompt stands in when the agent described nothing', () async {
      final shade = _Shade();
      final transport = FakeShellTransport();
      final sessions = fakeShellSessions(transport, notifier: shade);
      final session = sessions.open(intent: testIntent(), _pine)!;
      await _settle();
      transport.opened.single.emit(request(desc: '', prompt: 'Passphrase:'));
      await _settle();

      expect(shade.events, ['up h1 PINE · Passphrase:']);

      await sessions.close(intent: testIntent(), _pine.id, session);
    });
  });
}

class _Shade implements PinNotifier {
  final events = <String>[];

  @override
  Future<void> raise({
    required String hostId,
    required String askId,
    required String text,
  }) async {
    events.add('up $hostId $text');
  }

  @override
  Future<void> withdraw(String hostId) async {
    events.add('down $hostId');
  }
}
