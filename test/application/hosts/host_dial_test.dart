import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/application/hosts/host_dial.dart';
import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';
import 'package:upgrade/platform/ssh/host_links.dart';
import 'package:upgrade/platform/ssh/keys.dart';

import '../../support/host_failure_matchers.dart';
import '../../support/host_links.dart';

const _pine = Host(
  id: 'h1',
  name: 'pine',
  address: '10.0.2.2',
  port: 22,
  user: 'developer',
  keyId: 'k1',
);

void main() {
  test('a host whose private key is gone is refused before any dial', () async {
    final dial = FakeDial();
    final container = ProviderContainer(
      overrides: [
        privateKeyStoreProvider.overrideWithValue(MemoryPrivateKeyStore()),
        hostLinksProvider.overrideWithValue(HostLinks(dial: dial.call)),
      ],
    );
    addTearDown(container.dispose);

    await expectLater(
      container.read(hostDialProvider)(_pine, HostUse.devices),
      throwsA(isFailureOf(HostFailureKind.keyRejected)),
    );
    expect(dial.dials, 0);
  });
}
