import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/application/providers.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/data/repositories/settings_repository.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/ssh/host_links.dart';
import 'package:upgrade/platform/voice/mic_relay.dart';

final claudeVoiceProvider = StreamProvider<bool>(
  (ref) => ref
      .watch(settingsRepositoryProvider)
      .watchFlag(SettingsRepository.voiceClaudeCode, orElse: false),
);

final micRelayOpenerProvider = Provider<Future<MicRelay> Function(Host host)>((
  ref,
) {
  final links = ref.read(hostLinksProvider);
  final keys = ref.read(ed25519KeysProvider);
  return (host) async {
    final privateKey = await keys.privateKey(host.keyId);
    if (privateKey == null) throw StateError('no key for ${host.name}');
    final lease = await links.lease(
      address: host.address,
      port: host.port,
      user: host.user,
      privateKey: privateKey,
      verifier: HostKeyVerifier.pinnedOnly(host.hostKey),
      use: HostUse.voice,
    );
    return SshMicRelay.open(lease);
  };
});
