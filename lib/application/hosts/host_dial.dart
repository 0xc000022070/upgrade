import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/ssh/host_links.dart';

typedef HostDial = Future<HostLease> Function(
  Host host,
  HostUse use, {
  HostKeyPrompt? prompt,
});

final hostDialProvider = Provider<HostDial>((ref) {
  final keys = ref.watch(ed25519KeysProvider);
  final keyPins = ref.watch(hostKeyPinsProvider);
  final links = ref.watch(hostLinksProvider);
  return (host, use, {prompt}) async {
    final privateKey = await keys.privateKey(host.keyId);
    if (privateKey == null) {
      throw HostFailure.keyRejected('no private key stored for ${host.keyId}');
    }
    return links.lease(
      address: host.address,
      port: host.port,
      user: host.user,
      privateKey: privateKey,
      verifier: keyPins.verifier(host.id, host.hostKey, prompt: prompt),
      use: use,
    );
  };
});
