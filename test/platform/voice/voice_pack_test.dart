import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/voice/parakeet.dart';
import 'package:upgrade/platform/voice/tiny_asr.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';

void main() {
  test(
    'a model that will not load fails the wait instead of hanging',
    () async {
      final voice = VoiceTranscriber(
        ModelStore(
          directory: Directory('${Directory.systemTemp.path}/no-voice-pack'),
          files: parakeetFiles,
          url: parakeetUrl,
        ),
        openParakeet,
      );
      final failed = expectLater(voice.heard, emits(isA<HeardFailed>()));
      voice.warm();
      await expectLater(
        voice.flush().timeout(const Duration(seconds: 30)),
        throwsA(isA<TranscriptionFailed>()),
      );
      await failed;
      voice.close();
    },
  );

  test('the pack is the model at a pinned revision and the pause detector', () {
    expect(parakeetFiles, hasLength(5));
    expect(modelBytes(parakeetFiles), 671220689);
    for (final file in parakeetFiles) {
      final url = parakeetUrl(file);
      expect(url.scheme, 'https');
      expect(url.pathSegments.last, file.name);
      if (file.name == 'silero_vad.onnx') {
        expect(url.host, 'github.com');
      } else {
        expect(url.host, 'huggingface.co');
        expect(url.path, matches(RegExp(r'/resolve/[0-9a-f]{40}/')));
      }
    }
  });

  test('the small pack comes gzipped from a pinned revision', () {
    expect(modelBytes(tinyAsrFiles), 43570770);
    for (final file in tinyAsrFiles) {
      final url = tinyAsrUrl(file);
      expect(url.scheme, 'https');
      expect(url.host, 'huggingface.co');
      expect(url.path, matches(RegExp(r'/resolve/[0-9a-f]{40}/')));
      expect(url.pathSegments.last, '${file.name}.gz');
    }
  });

  test('settled words come before the guess at what follows them', () {
    const events =
        '[{"type":"commit","words":[{"text":"restart"},{"text":"the"}]},'
        '{"type":"eou"},'
        '{"type":"partial","open":[{"text":"engine"}],"tail":[{"text":"now"}]}]';
    expect(tinyAsrWords(events), [
      ('restart the', true),
      ('engine now', false),
    ]);
    expect(tinyAsrWords('[{"type":"partial","open":[],"tail":[]}]'), [
      ('', false),
    ]);
  });

  test('pcm reads as little-endian samples', () {
    final pcm = ByteData(4)
      ..setInt16(0, 16384, Endian.little)
      ..setInt16(2, -32768, Endian.little);
    expect(pcmSamples(pcm.buffer.asUint8List()), [0.5, -1.0]);
  });
}
