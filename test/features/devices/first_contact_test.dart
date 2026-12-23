import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/application/hosts/host_providers.dart';
import 'package:upgrade/application/navigation.dart';
import 'package:upgrade/data/pinned_host_key.dart';
import 'package:upgrade/data/repositories/host_repository.dart';
import 'package:upgrade/features/devices/device_dock.dart';
import 'package:upgrade/platform/devices/device_link.dart';
import 'package:upgrade/platform/ssh/host_keys.dart';
import 'package:upgrade/platform/ssh/host_links.dart';
import 'package:upgrade/platform/ssh/keys.dart';

import '../../support/host_links.dart';
import '../../support/themed_app.dart';

const _pine = Host(
  id: 'h1',
  name: 'pine',
  address: '10.0.2.2',
  port: 22,
  user: 'developer',
  keyId: 'k1',
);

const _pixel = HostDevice(
  kind: DeviceKind.android,
  id: 'emulator-5554',
  name: 'pixel_7-api36',
);

void main() {
  testWidgets('one TRUST answers every dial first contact makes', (
    tester,
  ) async {
    final store = MemoryPrivateKeyStore();
    await store.write(_pine.keyId, 'PRIVATE');
    final dial = FakeDial()
      ..accept = PinnedHostKey(
        type: 'ssh-ed25519',
        fingerprint: 'SHA256:vm',
        pinnedAt: DateTime(2026),
      );
    final links = HostLinks(dial: dial.call);
    final pinned = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          privateKeyStoreProvider.overrideWithValue(store),
          hostLinksProvider.overrideWithValue(links),
          hostKeyPinsProvider.overrideWithValue(
            HostKeyPins(
              store: (hostId, key) async => pinned.add(key.fingerprint),
              forget: (_) async {},
            ),
          ),
        ],
        child: MaterialApp(
          theme: testTheme,
          navigatorKey: rootNavigatorKey,
          home: const Scaffold(),
        ),
      ),
    );
    final link = ProviderScope.containerOf(
      tester.element(find.byType(Scaffold)),
    ).read(deviceLinkOpenerProvider)(() => _pine);

    unawaited(link.list().then((_) {}, onError: (_) {}));
    final frames = link.frames(_pixel).listen((_) {}, onError: (_) {});
    await tester.pumpAndSettle();
    expect(dial.dials, greaterThan(1));
    expect(find.text('TRUST'), findsOneWidget);

    await tester.tap(find.text('TRUST'));
    await tester.pumpAndSettle();
    expect(find.text('TRUST'), findsNothing);
    expect(pinned.toSet(), {'SHA256:vm'});
    expect(dial.clients, hasLength(dial.dials));

    final before = dial.dials;
    unawaited(link.read('true').then((_) {}, onError: (_) {}));
    await tester.pumpAndSettle();
    expect(find.text('TRUST'), findsNothing);
    expect(dial.dials, lessThanOrEqualTo(before + 1));

    unawaited(frames.cancel());
    await link.close();
    links.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 5));
  });
}
