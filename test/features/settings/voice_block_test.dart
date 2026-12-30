import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/application/providers.dart';
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/data/database.dart';
import 'package:upgrade/features/settings/voice_block.dart';
import 'package:upgrade/platform/voice/voice_model.dart';

import '../../support/native_plugins.dart';
import '../../support/platform_channels.dart';
import '../../support/themed_app.dart';

class _Pack extends VoicePack {
  _Pack(super.model, this.first);

  final VoicePackState first;

  @override
  VoicePackState build() => first;
}

void main() {
  late AppDatabase db;

  setUp(() {
    stubDeviceChannels();
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() => db.close());

  Future<void> show(
    WidgetTester tester, {
    required VoicePackState small,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        retry: noRetry,
        overrides: [
          ...featureTestOverrides(db),
          voiceModelProvider(VoiceModel.parakeet).overrideWith(
            () => _Pack(VoiceModel.parakeet, const VoicePackReady()),
          ),
          voiceModelProvider(VoiceModel.tinyAsr)
              .overrideWith(() => _Pack(VoiceModel.tinyAsr, small)),
        ],
        child: MaterialApp(
          theme: testTheme,
          home: const Material(child: VoiceSettingsBlock()),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('one pack leaves nothing to pick', (tester) async {
    await show(tester, small: const VoicePackOff());
    expect(find.text('PARAKEET VOICE PACK'), findsOneWidget);
    expect(find.text('TINYASR VOICE PACK'), findsOneWidget);
    expect(find.text('VOICE HEARS WITH'), findsNothing);
    await unmount(tester);
  });

  testWidgets('with both packs a tap picks the one that hears', (tester) async {
    await show(tester, small: const VoicePackReady());
    final container = ProviderScope.containerOf(
      tester.element(find.byType(VoiceSettingsBlock)),
    );
    expect(container.read(voiceHearingProvider), VoiceModel.parakeet);
    await tester.tap(find.text('TINYASR'));
    await tester.pump();
    expect(container.read(voiceHearingProvider), VoiceModel.tinyAsr);
    await unmount(tester);
  });
}
