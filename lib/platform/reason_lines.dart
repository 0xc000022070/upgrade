import 'dart:io';

import 'package:upgrade/platform/device.dart';

enum ReasonLine {
  unresolved('unresolved', names: true, hint: 'check the address or DNS'),
  unreachable('unreachable', names: true),
  offline('phone offline', hint: 'the phone has no network'),
  noRoute('no route', names: true, hint: 'no network path to the host'),
  timedOut('timed out', names: true, hint: 'host down, asleep or firewalled'),
  refused('refused', names: true, hint: 'nothing listening on that port'),
  handshakeFailed(
    'handshake failed',
    hint: "check sshd's banner and algorithms",
  ),
  keyRejected('key rejected', hint: 'the host does not accept this key'),
  shellRefused('shell refused'),
  streamClosed('stream closed'),
  hostKeyUnverified(
    'host key unverified',
    hint: 'verify the host key in MACHINES',
  ),
  hostKeyChanged('host key changed', hint: 'the host is not the one pinned'),
  hostBusy('host busy'),

  protocolMismatch('protocol mismatch'),
  noEngine('no engine'),
  noHerdr('no herdr'),
  rexUnavailable('rex unavailable'),

  tunnelRefused('tunnel refused'),
  authUnsupported('auth unsupported'),
  usernameNeeded('VNC username missing'),
  passwordNeeded('VNC password missing'),
  passwordRejected('VNC credentials rejected'),

  notABundle('not a bundle'),
  newerBundle('newer bundle'),
  wrongPassphrase('wrong passphrase'),
  bundleIncomplete('bundle incomplete'),
  noPicker('no picker'),

  bootTimedOut('not booted in 3 min'),
  noDeviceTools('no emulator or xcrun'),
  noAvdManager('no avdmanager'),
  noSystemImage('no system image'),
  noRuntime('no simulator runtime');

  const ReasonLine(this.words, {this.names = false, this.hint});

  final String words;

  final bool names;

  final String? hint;

  String on(String host, {String? address}) {
    if (!names) return words;
    final line = '${host.toLowerCase()} $words';
    return this != refused &&
            address != null &&
            Device.vpn == false &&
            isTailnetAddress(address)
        ? '$line · vpn off'
        : line;
  }

  String get short => words.toUpperCase();

  String reason(String host, {String? address, Object? protocol}) =>
      this == protocolMismatch
      ? protocolLine(protocol)
      : on(host, address: address);

  String shortReason({Object? protocol}) =>
      (this == protocolMismatch ? protocolLine(protocol) : words).toUpperCase();
}

String protocolLine(Object? protocol) => 'protocol ${protocol ?? '?'}';

bool isTailnetAddress(String address) {
  final ip = InternetAddress.tryParse(address);
  if (ip == null) {
    final name = address.toLowerCase();
    return name.endsWith('.ts.net') || name.endsWith('.ts.net.');
  }
  final b = ip.rawAddress;
  return switch (ip.type) {
    InternetAddressType.IPv4 => b[0] == 100 && (b[1] & 0xc0) == 64,
    InternetAddressType.IPv6 =>
      b[0] == 0xfd &&
          b[1] == 0x7a &&
          b[2] == 0x11 &&
          b[3] == 0x5c &&
          b[4] == 0xa1 &&
          b[5] == 0xe0,
    _ => false,
  };
}
