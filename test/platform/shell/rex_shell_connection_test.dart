import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/data/pinned_host_key.dart';
import 'package:upgrade/platform/rex/rex_target.dart';
import 'package:upgrade/platform/rex/rex_terminal.dart';
import 'package:upgrade/platform/shell/rex_shell_connection.dart';
import 'package:upgrade/platform/ssh/connection_supervisor.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/ssh/host_links.dart';

import '../../support/fake_rex.dart';
import '../../support/host_links.dart';
import '../../support/reasons.dart';

void main() {
  test('asleep a rex tab holds neither the terminal nor a link', () async {
    final rex = await FakeRex.start();
    addTearDown(rex.close);
    final dial = FakeDial();
    final links = HostLinks(dial: dial.call);
    addTearDown(links.close);
    Future<RexTerminal> attach(RexTarget target, RexSize size) =>
        RexTerminal.open(
          dial: rex.dial,
          target: target,
          size: size,
          within: const Duration(seconds: 10),
        );
    const size = (columns: 40, rows: 20, cellWidthPx: 0, cellHeightPx: 0);

    final tab =
        await SshConnector(
          links: links,
          timeout: const Duration(seconds: 10),
        ).establish(
          address: '10.0.0.2',
          port: 22,
          user: 'dev',
          privateKey: 'key',
          verifier: HostKeyVerifier.pinnedOnly(
            PinnedHostKey(
              type: 'ssh-ed25519',
              fingerprint: 'SHA256:vm',
              pinnedAt: DateTime(2026),
            ),
          ),
          reason: UserAction(testIntent()),
          startup: (supervisor) async => RexShellConnection(
            supervisor,
            await attach(RexBlock(rexSession, rexBlock), size),
            size: size,
            attach: attach,
          ),
        );
    final screens = <String>[];
    tab.snapshots.listen((bytes) => screens.add(String.fromCharCodes(bytes)));

    links.sleep();
    await tab.suspend(AppSuspended(testSignal()));
    expect(links.open, 0);
    await expectLater(rex.gone.future, completes);

    links.wake();
    await tab.resume(AppResumed(testSignal()));
    await pumpEventQueue();
    expect(links.open, 1);
    expect(dial.dials, 2);
    expect(screens, ['SNAP1', 'SNAP2']);
    expect(tab.ended, isNull);
    await tab.close(UserClosed(testIntent()));
  });
}
