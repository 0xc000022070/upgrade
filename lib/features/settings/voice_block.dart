import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:upgrade/application/claude_voice.dart';
import 'package:upgrade/application/providers.dart';
import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/data/repositories/settings_repository.dart';
import 'package:upgrade/design/components/panel.dart';
import 'package:upgrade/design/components/segment_switch.dart';
import 'package:upgrade/design/spacing.dart';
import 'package:upgrade/design/tokens.dart';
import 'package:upgrade/platform/voice/voice_model.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';

String voicePackSubtitle(VoiceModel model, VoicePackState state) {
  final size = '${(modelBytes(model.files) / 1e6).round()} MB';
  return switch (state) {
    VoicePackOff(fault: ModelFault.corrupt) => 'PACK CORRUPT',
    VoicePackOff(fault: ModelFault.failed) => 'DOWNLOAD FAILED',
    VoicePackOff() =>
      '$size DOWNLOAD · STAYS ON THE PHONE · ${model.languages}',
    VoicePackFetching(:final progress) =>
      'DOWNLOADING ${(progress * 100).floor()}%',
    VoicePackReady() => 'INSTALLED · $size · ${model.languages}',
  };
}

class VoiceSettingsBlock extends ConsumerWidget {
  const VoiceSettingsBlock({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final states = {
      for (final model in VoiceModel.values)
        model: ref.watch(voiceModelProvider(model)),
    };
    final hearing = ref.watch(voiceHearingProvider);
    final claude = ref.watch(claudeVoiceProvider).value ?? false;
    return Panel(
      title: '[ VOICE ]',
      bodyPadding: panelRowsPadding,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final MapEntry(key: model, value: state) in states.entries)
              SwitchListTile.adaptive(
                key: ValueKey('settings-voice-${model.name}'),
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '${model.label} VOICE PACK',
                  style: context.tokens.rowTitle,
                ),
                subtitle: Text(
                  voicePackSubtitle(model, state),
                  style: context.tokens.rowSubtitle,
                ),
                value: state is! VoicePackOff,
                onChanged: (on) {
                  final pack = ref.read(voiceModelProvider(model).notifier);
                  unawaited(on ? pack.enable() : pack.disable());
                },
              ),
            if (hearing != null &&
                states.values.every((state) => state is VoicePackReady)) ...[
              const SizedBox(height: Spacing.sm),
              Text('VOICE HEARS WITH', style: context.tokens.label),
              SegmentSwitch(
                labels: [for (final model in VoiceModel.values) model.label],
                currentIndex: hearing.index,
                onSelected: (index) => unawaited(
                  ref
                      .read(voiceChoiceProvider.notifier)
                      .choose(VoiceModel.values[index]),
                ),
              ),
            ],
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
