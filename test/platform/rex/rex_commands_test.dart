import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/rex/rex_commands.dart';
import 'package:upgrade/platform/shell/shell_launch.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

import '../../support/fake_rex.dart';
import '../../support/host_failure_matchers.dart';

void main() {
  test('sessions parse, and one that does not is left out', () {
    final sessions = RexCommands.parseSessions(
      [
        '',
        jsonEncode(rexView(blocks: const [rexBlock, rexNewBlock])),
        'not json',
        jsonEncode(rexView(label: 'phone', blocks: const [])),
      ].join('\x1e'),
    );
    expect([for (final session in sessions) session.label], ['work', 'phone']);
    expect(
      [for (final terminal in sessions.first.terminals) terminal.place],
      ['shell · pane 1', 'shell · pane 2'],
    );
    expect(sessions.first.focused!.target.block, rexNewBlock);
    expect(sessions.last.terminals, isEmpty);

    LaunchTargets targets(int count) => LaunchTargets(
      herdrSessions: const [],
      workspaces: const [],
      tmux: const [],
      rex: RexCommands.parseSessions(
        [
          '',
          jsonEncode(
            rexView(label: 'phone', blocks: [if (count > 0) rexBlock]),
          ),
        ].join('\x1e'),
      ),
      hasHerdr: false,
      hasTmux: false,
      hasRex: true,
    );
    expect(targets(1).nextRexName, 'phone-2');
    expect(targets(0).nextRexName, 'phone');
  });

  test('the socket path is read out of its URL', () {
    expect(
      RexCommands.parseSocket(
        '{"endpoint":"unix:///Users/a/Application%20Support/rex/server.sock"}',
      ),
      '/Users/a/Application Support/rex/server.sock',
    );
    for (final answer in [
      '',
      'no-rex\n',
      '{"endpoint":"tcp://10.0.0.1:1"}',
      '{"endpoint":"unix:///run/%ff.sock"}',
    ]) {
      expect(
        () => RexCommands.parseSocket(answer),
        throwsA(isFailureOf(HostFailureKind.rexUnavailable)),
        reason: answer,
      );
    }
  });
}
