import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';

void main() {
  test(
    'a model that will not load fails the wait instead of hanging',
    () async {
      final voice = VoiceTranscriber(
        ModelStore(
          directory: Directory('${Directory.systemTemp.path}/no-voice-pack'),
          files: voicePackFiles,
          url: voicePackUrl,
        ),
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
    expect(voicePackFiles, hasLength(5));
    expect(modelBytes(voicePackFiles), 671220689);
    for (final file in voicePackFiles) {
      final url = voicePackUrl(file);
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

  test('pcm reads as little-endian samples', () {
    final pcm = ByteData(4)
      ..setInt16(0, 16384, Endian.little)
      ..setInt16(2, -32768, Endian.little);
    expect(pcmSamples(pcm.buffer.asUint8List()), [0.5, -1.0]);
  });
}
