import 'package:upgrade/platform/voice/parakeet.dart';
import 'package:upgrade/platform/voice/tiny_asr.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';

enum VoiceModel {
  parakeet(
    label: 'PARAKEET',
    languages: '25 LANGUAGES',
    directory: 'voice-pack',
    files: parakeetFiles,
    url: parakeetUrl,
    open: openParakeet,
  ),
  tinyAsr(
    label: 'TINYASR',
    languages: 'EN ES IT PT',
    directory: 'tinyasr',
    files: tinyAsrFiles,
    url: tinyAsrUrl,
    open: openTinyAsr,
  );

  const VoiceModel({
    required this.label,
    required this.languages,
    required this.directory,
    required this.files,
    required this.url,
    required this.open,
  });

  final String label;
  final String languages;
  final String directory;
  final List<ModelFile> files;
  final Uri Function(ModelFile file) url;
  final OpenEngine open;
}
