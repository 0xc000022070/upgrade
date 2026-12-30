import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'package:upgrade/platform/voice/voice_pack.dart';

const _vadFile = 'silero_vad.onnx';

const _revision = '402e1190ce85b9793118ee223db21fb0d12f52db';

const parakeetFiles = <ModelFile>[
  (
    name: 'encoder.int8.onnx',
    bytes: 652282345,
    sha256: 'b43072e1b721f18a3df03fcfeb763ff7c4debdf29843598a3aba2f703e2780a3',
  ),
  (
    name: 'decoder.int8.onnx',
    bytes: 11845274,
    sha256: '1fab98fe6c12aded87d2da66272cc9e148d0a0044ce3850a12fe56302ec4a922',
  ),
  (
    name: 'joiner.int8.onnx',
    bytes: 6355277,
    sha256: '8a71aaccfdba3d451775507a889afd2257d2e754463fd81095a8c8f290f924c2',
  ),
  (
    name: 'tokens.txt',
    bytes: 93939,
    sha256: 'd58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d',
  ),
  (
    name: _vadFile,
    bytes: 643854,
    sha256: '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
  ),
];

Uri parakeetUrl(ModelFile file) => file.name == _vadFile
    ? Uri.https(
        'github.com',
        '/k2-fsa/sherpa-onnx/releases/download/asr-models/$_vadFile',
      )
    : Uri.https(
        'huggingface.co',
        '/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-ultra-int8/resolve/'
            '$_revision/${file.name}',
      );

const _vadWindow = 512;

const _guessEvery = voiceRate ~/ 4;

// The detector calls a soft first word silence, so a phrase is heard from a
// little before where it says speech starts.
const _lead = voiceRate ~/ 4;

const _keep = voiceRate;

SpeechEngine openParakeet(List<String> paths, Say say) {
  final [encoder, decoder, joiner, tokens, vad] = paths;
  sherpa.initBindings();
  return _Parakeet(
    sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          transducer: sherpa.OfflineTransducerModelConfig(
            encoder: encoder,
            decoder: decoder,
            joiner: joiner,
          ),
          tokens: tokens,
          modelType: 'nemo_transducer',
          numThreads: math.min(4, Platform.numberOfProcessors),
          debug: false,
        ),
      ),
    ),
    sherpa.VoiceActivityDetector(
      config: sherpa.VadModelConfig(
        sileroVad: sherpa.SileroVadModelConfig(
          model: vad,
          minSilenceDuration: 0.35,
          maxSpeechDuration: 12,
        ),
        debug: false,
      ),
      bufferSizeInSeconds: 30,
    ),
    say,
  );
}

class _Parakeet implements SpeechEngine {
  _Parakeet(this._recognizer, this._vad, this._say);

  final sherpa.OfflineRecognizer _recognizer;
  final sherpa.VoiceActivityDetector _vad;
  final Say _say;

  var _open = Float32List(0);
  var _openAt = 0;
  var _fed = 0;
  var _guessed = 0;
  var _speaking = false;

  @override
  void hear(Float32List samples) {
    _open = joinSamples([_open, samples]);
    while (_fed + _vadWindow <= _open.length) {
      _vad.acceptWaveform(
        Float32List.sublistView(_open, _fed, _fed + _vadWindow),
      );
      _fed += _vadWindow;
    }
    if (_settle()) {
      _guessed = 0;
      _speaking = false;
    }
    _speaking = _speaking || _vad.isDetected();
    if (!_speaking && _open.length > _keep * 2) {
      _drop(_open.length - _keep);
    } else if (_speaking && _open.length - _guessed >= _guessEvery) {
      _guessed = _open.length;
      _say(_words(_open), settled: false);
    }
  }

  void _drop(int count) {
    _open = Float32List.fromList(Float32List.sublistView(_open, count));
    _openAt += count;
    _fed -= count;
  }

  bool _settle() {
    var settled = false;
    while (!_vad.isEmpty()) {
      final segment = _vad.front();
      _vad.pop();
      final start = segment.start - _openAt;
      final end = start + segment.samples.length;
      _say(
        _words(Float32List.sublistView(_open, math.max(0, start - _lead), end)),
        settled: true,
      );
      _drop(end);
      settled = true;
    }
    return settled;
  }

  String _words(Float32List samples) {
    final stream = _recognizer.createStream();
    try {
      stream.acceptWaveform(samples: samples, sampleRate: voiceRate);
      _recognizer.decode(stream);
      return _recognizer.getResult(stream).text.trim();
    } finally {
      stream.free();
    }
  }

  @override
  void finish() {
    _vad.flush();
    _settle();
    reset();
  }

  @override
  void reset() {
    _vad
      ..reset()
      ..clear();
    _open = Float32List(0);
    _openAt = 0;
    _fed = 0;
    _guessed = 0;
    _speaking = false;
  }

  @override
  void free() {
    _recognizer.free();
    _vad.free();
  }
}
