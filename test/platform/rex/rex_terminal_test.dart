import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/rex/rex_socket.dart';
import 'package:upgrade/platform/rex/rex_stream.dart';
import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/rex/rex_terminal.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

import '../../support/fake_rex.dart';
import '../../support/host_failure_matchers.dart';

const _size = (columns: 40, rows: 20, cellWidthPx: 0, cellHeightPx: 0);

/// A local socket behind the interface an SSH forward has.
class _Forward implements SSHForwardChannel {
  _Forward(this._socket) {
    _sent.stream.pipe(_socket).ignore();
  }

  final Socket _socket;
  final _sent = StreamController<List<int>>();

  @override
  Stream<Uint8List> get stream => _socket;

  @override
  StreamSink<List<int>> get sink => _sent.sink;

  @override
  void destroy() => _socket.destroy();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late FakeRex rex;
  late List<String> seen;

  setUp(() async {
    rex = await FakeRex.start();
    seen = [];
  });
  tearDown(() => rex.close());

  Future<RexTerminal> open([
    RexTarget? target,
    RexDial? dial,
    Duration within = const Duration(seconds: 10),
  ]) async {
    final terminal = await RexTerminal.open(
      dial: dial ?? rex.dial,
      target: target ?? RexBlock(rexSession, rexBlock),
      size: _size,
      within: within,
    );
    terminal.events.listen(
      (event) => seen.add(switch (event) {
        RexSnapshot(:final bytes) => 'snapshot ${utf8.decode(bytes)}',
        RexOutput(:final bytes) => 'output ${utf8.decode(bytes)}',
        RexDisplaced() => 'displaced',
        RexExited(:final code) => 'exited $code',
        RexResized() => 'resized',
      }),
      onError: (Object error) => seen.add('$error'),
      onDone: () => seen.add('done'),
    );
    addTearDown(terminal.close);
    return terminal;
  }

  Future<void> until(bool Function() done) async {
    final clock = Stopwatch()..start();
    while (!done()) {
      if (clock.elapsed > const Duration(seconds: 5)) {
        fail('not reached: $seen ${rex.methods}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  void type(RexTerminal terminal, String text) =>
      terminal.write(utf8.encode(text));

  test(
    'a terminal is owned and sized before its screen is asked for',
    () async {
      await open();
      await until(() => seen.isNotEmpty);
      expect(rex.methods, [
        'session.attach',
        'session.own_block',
        'com.superlogical.terminal.resize',
        'data.connect',
      ]);
      expect(seen, ['snapshot SNAP1']);
      rex.output('hi');
      await until(() => seen.length == 2);
      expect(seen.last, 'output hi');
    },
  );

  test('the wire runs over an SSH forward', () async {
    final terminal = await open(
      null,
      () async => RexTunnelSocket(_Forward(await rex.dial())),
    );
    type(terminal, 'ls');
    await until(() => seen.isNotEmpty && rex.written.isNotEmpty);
    expect(rex.written, ['ls']);
    await terminal.close();
    await until(() => rex.hungUp);
  });

  test('a server that goes silent halfway is hung up on', () async {
    rex.mute = true;
    final sockets = <Socket>[];
    await expectLater(
      open(null, () async {
        final socket = await rex.dial();
        sockets.add(socket);
        return socket;
      }, const Duration(milliseconds: 300)),
      throwsA(isA<TimeoutException>()),
    );
    expect(sockets, hasLength(2));
    await until(() => rex.hungUp && rex.streams.single.closeCode != null);
  });

  test('a message that is not JSON is passed over', () async {
    await open();
    rex.output('\x1b_rex1;7;{\x1b\\still here');
    await until(() => seen.length == 2);
    expect(seen.last, 'output still here');
  });

  test('typing waits for the write before it and goes out together', () async {
    final terminal = await open();
    final held = rex.holdWrites = Completer();
    type(terminal, 'a');
    await until(() => rex.written.isNotEmpty);
    type(terminal, 'b');
    type(terminal, 'c');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(rex.written, ['a']);
    held.complete();
    await until(() => rex.written.length == 2);
    expect(rex.written, ['a', 'bc']);
  });

  test('a long paste is cut between characters, never inside one', () async {
    final terminal = await open();
    final paste = '${'x' * 8191}\u{1F996}end';
    type(terminal, paste);
    await until(() => rex.written.length == 2);
    expect(rex.written, ['x' * 8191, '\u{1F996}end']);
  });

  test(
    'another client taking the terminal holds the screen until typing',
    () async {
      final terminal = await open();
      await until(() => seen.isNotEmpty);
      rex.sized('client:desktop');
      rex.output('their redraw');
      await until(() => seen.contains('displaced'));
      type(terminal, '\x1b[I');
      type(terminal, '\x1b[<64;1;1M');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rex.streams, hasLength(1));

      type(terminal, 'q');
      await until(() => rex.written.isNotEmpty && seen.length == 3);
      expect(seen, ['snapshot SNAP1', 'displaced', 'snapshot SNAP2']);
      expect(rex.written, ['q']);
      expect(rex.streams, hasLength(2));
      expect(rex.methods.where((m) => m == 'session.own_block'), hasLength(2));
    },
  );

  test('a terminal another client handed back draws again by itself', () async {
    await open();
    await until(() => seen.isNotEmpty);
    rex.sized('client:desktop');
    await until(() => seen.contains('displaced'));
    rex.sized(rexClient);
    await until(() => seen.contains('snapshot SNAP2'));
  });

  test('a program that exits ends the terminal once', () async {
    await open();
    rex.say({'type': 'child_exited', 'exit_code': 3});
    await until(() => seen.contains('done'));
    expect(seen, ['snapshot SNAP1', 'exited 3', 'done']);
    await until(() => rex.hungUp);
  });

  test(
    'a terminal closed on the server is over, a lost stream is not',
    () async {
      await open();
      await until(() => seen.isNotEmpty);
      await rex.streams.last.close(4000, 'block closed');
      await until(() => seen.contains('done'));
      expect(seen, ['snapshot SNAP1', 'exited 0', 'done']);

      seen.clear();
      await open();
      await until(() => seen.isNotEmpty);
      await rex.streams.last.close(1001);
      await until(() => seen.contains('done'));
      expect(seen[1], contains('streamClosed'));
    },
  );

  test('a terminal that is gone is not opened as another', () async {
    await expectLater(
      open(RexBlock(rexSession, rexNewBlock)),
      throwsA(isFailureOf(HostFailureKind.rexUnavailable)),
    );
    expect(rex.methods, ['session.attach']);
  });

  test('a server that speaks another protocol says so', () async {
    rex.refuse = 'no common API revision';
    await expectLater(
      open(),
      throwsA(
        isA<HostFailure>()
            .having((f) => f.kind, 'kind', HostFailureKind.rexUnavailable)
            .having((f) => f.detail, 'detail', contains('no common API')),
      ),
    );
  });

  test(
    'a name joins its session, creates it, or fills an emptied one',
    () async {
      expect((await open(RexNamed('work'))).target.block, rexBlock);
      expect(rex.methods.take(2), ['session.list', 'session.attach']);

      rex.calls.clear();
      await open(RexNamed('phone'));
      expect(rex.methods.take(3), [
        'session.list',
        'session.create',
        'session.attach',
      ]);

      rex
        ..calls.clear()
        ..empty = true;
      expect((await open(RexNamed('work'))).target.block, rexNewBlock);
      expect(rex.methods.take(3), [
        'session.list',
        'session.attach',
        'session.new_window',
      ]);
    },
  );
}
