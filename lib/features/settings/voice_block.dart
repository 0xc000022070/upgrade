import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:upgrade/application/claude_voice.dart';
import 'package:upgrade/application/providers.dart';
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/data/repositories/settings_repository.dart';
import 'package:upgrade/design/components/panel.dart';
import 'package:upgrade/design/tokens.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';

final _size = '${(modelBytes(voicePackFiles) / 1e6).round()} MB';

String voicePackSubtitle(VoicePackState state) => switch (state) {
  VoicePackOff(fault: ModelFault.corrupt) => 'PACK CORRUPT',
  VoicePackOff(fault: ModelFault.failed) => 'DOWNLOAD FAILED',
  VoicePackOff() => '$_size DOWNLOAD · STAYS ON THE PHONE',
  VoicePackFetching(:final progress) =>
    'DOWNLOADING ${(progress * 100).floor()}%',
  VoicePackReady() => 'INSTALLED · $_size',
};

class VoiceSettingsBlock extends ConsumerWidget {
  const VoiceSettingsBlock({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(voicePackProvider);
    final pack = ref.read(voicePackProvider.notifier);
    final claude = ref.watch(claudeVoiceProvider).value ?? false;
    return Panel(
      title: '[ VOICE ]',
      bodyPadding: panelRowsPadding,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile.adaptive(
              key: const ValueKey('settings-voice-pack'),
              contentPadding: EdgeInsets.zero,
              title: Text('VOICE PACK', style: context.tokens.rowTitle),
              subtitle: Text(
                voicePackSubtitle(state),
                style: context.tokens.rowSubtitle,
              ),
              value: state is! VoicePackOff,
              onChanged: (on) => unawaited(on ? pack.enable() : pack.disable()),
            ),
            SwitchListTile.adaptive(
              key: const ValueKey('settings-voice-claude'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                'CLAUDE CODE DICTATION',
                style: context.tokens.rowTitle,
              ),
              subtitle: Text(
                'SENDS YOUR VOICE TO ANTHROPIC · HOST NEEDS PIPEWIRE OR PULSEAUDIO',
                style: context.tokens.rowSubtitle.copyWith(
                  color: context.tokens.warning,
                ),
              ),
              value: claude,
              onChanged: (on) => unawaited(
                ref
                    .read(settingsRepositoryProvider)
                    .setFlag(SettingsRepository.voiceClaudeCode, on),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
