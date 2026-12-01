import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

typedef ModelFile = ({String name, int bytes, String sha256});

const voiceRate = 16000;

const _vadFile = 'silero_vad.onnx';

const _packRevision = '402e1190ce85b9793118ee223db21fb0d12f52db';

const voicePackFiles = <ModelFile>[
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

Uri voicePackUrl(ModelFile file) => file.name == _vadFile
    ? Uri.https(
        'github.com',
        '/k2-fsa/sherpa-onnx/releases/download/asr-models/$_vadFile',
      )
    : Uri.https(
        'huggingface.co',
        '/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-ultra-int8/resolve/'
            '$_packRevision/${file.name}',
      );

int modelBytes(List<ModelFile> files) =>
    files.fold(0, (sum, file) => sum + file.bytes);

enum ModelFault { failed, corrupt, cancelled }

class ModelFetchException implements Exception {
  const ModelFetchException(this.fault);

  final ModelFault fault;

  @override
  String toString() => 'ModelFetchException(${fault.name})';
}

const _fetchWait = Duration(seconds: 20);

class ModelStore {
  ModelStore({
    required this.directory,
    required this.files,
    required this.url,
    HttpClient Function()? httpClient,
  }) : _httpClient = httpClient ?? HttpClient.new;

  final Directory directory;
  final List<ModelFile> files;
  final Uri Function(ModelFile file) url;
  final HttpClient Function() _httpClient;

  HttpClient? _client;
  var _cancelled = false;

  String path(ModelFile file) => p.join(directory.path, file.name);

  Future<bool> ready() async {
    for (final file in files) {
      final target = File(path(file));
      if (!await target.exists() || await target.length() != file.bytes) {
        return false;
      }
    }
    return true;
  }

  Future<void> fetch(void Function(double progress) onProgress) async {
    final client = _httpClient()..connectionTimeout = _fetchWait;
    _client = client;
    _cancelled = false;
    final total = modelBytes(files);
    var done = 0;
    try {
      await directory.create(recursive: true);
      for (final file in files) {
        final target = File(path(file));
        if (await target.exists() && await target.length() == file.bytes) {
          done += file.bytes;
          onProgress(done / total);
          continue;
        }
        final base = done;
        await _fetchOne(client, file, target, (got) {
          onProgress((base + got) / total);
        });
        done += file.bytes;
      }
    } on ModelFetchException catch (error) {
      await delete();
      throw ModelFetchException(
        _cancelled ? ModelFault.cancelled : error.fault,
      );
    } on Object {
      await delete();
      throw ModelFetchException(
        _cancelled ? ModelFault.cancelled : ModelFault.failed,
      );
    } finally {
      client.close(force: true);
      if (identical(_client, client)) _client = null;
    }
  }

  Future<void> _fetchOne(
    HttpClient client,
    ModelFile file,
    File target,
    void Function(int got) onBytes,
  ) async {
    final request = await client.getUrl(url(file)).timeout(_fetchWait);
    final response = await request.close().timeout(_fetchWait);
    if (response.statusCode != HttpStatus.ok) {
      throw const ModelFetchException(ModelFault.failed);
    }
    final part = File('${target.path}.part');
    final sink = part.openWrite();
    final digest = _DigestSink();
    final hashing = sha256.startChunkedConversion(digest);
    var got = 0;
    try {
      await for (final chunk in response.timeout(_fetchWait)) {
        if (_cancelled) throw const ModelFetchException(ModelFault.cancelled);
        got += chunk.length;
        if (got > file.bytes) {
          throw const ModelFetchException(ModelFault.corrupt);
        }
        hashing.add(chunk);
        sink.add(chunk);
        onBytes(got);
      }
    } finally {
      await sink.close();
    }
    hashing.close();
    if (got != file.bytes || digest.value.toString() != file.sha256) {
      throw const ModelFetchException(ModelFault.corrupt);
    }
    await part.rename(target.path);
  }

  void cancel() {
    _cancelled = true;
    _client?.close(force: true);
  }

  Future<void> delete() async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // ignored: already gone, which is what was asked.
      return;
    }
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

Float32List pcmSamples(Uint8List pcm) {
  final data = ByteData.sublistView(pcm);
  final samples = Float32List(pcm.length ~/ 2);
  for (var i = 0; i < samples.length; i++) {
    samples[i] = data.getInt16(i * 2, Endian.little) / 32768;
  }
  return samples;
}

sealed class Heard {
  const Heard();
}

final class HeardPartial extends Heard {
  const HeardPartial(this.text);

  final String text;
}

final class HeardSettled extends Heard {
  const HeardSettled(this.text);

  final String text;
}

final class HeardFailed extends Heard {
  const HeardFailed();
}

abstract interface class Transcriber {
  Stream<Heard> get heard;

  void warm();

  void feed(Uint8List pcm);

  Future<void> flush();

  void drop();
}

class TranscriptionFailed implements Exception {
  const TranscriptionFailed(this.reason);

  final String reason;

  @override
  String toString() => 'TranscriptionFailed($reason)';
}

typedef _VoicePaths = ({
  String encoder,
  String decoder,
  String joiner,
  String tokens,
  String vad,
});

class VoiceTranscriber implements Transcriber {
  VoiceTranscriber(ModelStore store)
    : _paths = (
        encoder: store.path(store.files[0]),
        decoder: store.path(store.files[1]),
        joiner: store.path(store.files[2]),
        tokens: store.path(store.files[3]),
        vad: store.path(store.files[4]),
      );

  final _VoicePaths _paths;
  final _heard = StreamController<Heard>.broadcast();
  final _flushes = <int, Completer<void>>{};
  Future<SendPort>? _worker;
  Isolate? _isolate;
  ReceivePort? _replies;
  var _epoch = 0;
  var _flushId = 0;

  @override
  Stream<Heard> get heard => _heard.stream;

  @override
  void warm() => unawaited(_spawn().then<void>((_) {}, onError: (_) {}));

  Future<SendPort> _spawn() => _worker ??= _start();

  Future<SendPort> _start() async {
    final replies = _replies = ReceivePort();
    final ready = Completer<SendPort>();
    replies.listen((message) {
      switch (message) {
        case final SendPort worker:
          ready.complete(worker);
        case final int flushed:
          _flushes.remove(flushed)?.complete();
        case (final int epoch, final bool settled, final String text):
          if (epoch != _epoch) return;
          _heard.add(settled ? HeardSettled(text) : HeardPartial(text));
        case _:
          if (!ready.isCompleted) {
            ready.completeError(TranscriptionFailed('$message'));
          }
          if (identical(_replies, replies)) {
            _heard.add(const HeardFailed());
            close();
          }
      }
    });
    try {
      final isolate = _isolate = await Isolate.spawn(_serve, (
        replies.sendPort,
        _paths,
      ));
      isolate.addOnExitListener(replies.sendPort, response: 'closed');
      return await ready.future;
    } on Object {
      if (identical(_replies, replies)) close();
      rethrow;
    }
  }

  @override
  void feed(Uint8List pcm) => unawaited(
    _worker?.then<void>((worker) => worker.send(pcm), onError: (_) {}),
  );

  @override
  Future<void> flush() async {
    final worker = await _spawn();
    final id = _flushId++;
    final done = _flushes[id] = Completer<void>();
    worker.send(('flush', id));
    return done.future;
  }

  @override
  void drop() {
    final epoch = ++_epoch;
    for (final flush in _flushes.values) {
      flush.complete();
    }
    _flushes.clear();
    unawaited(
      _worker?.then<void>(
        (worker) => worker.send(('reset', epoch)),
        onError: (_) {},
      ),
    );
  }

  void close() {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _replies?.close();
    _replies = null;
    _worker = null;
    for (final flush in _flushes.values) {
      flush.completeError(const TranscriptionFailed('closed'));
    }
    _flushes.clear();
  }
}

const _vadWindow = 512;

// Speech is only called speech a quarter second in, so the open phrase keeps
// what came just before it.
const _lead = voiceRate ~/ 2;

const _guessEvery = voiceRate ~/ 4;

void _serve((SendPort, _VoicePaths) start) {
  final (out, paths) = start;
  final sherpa.OfflineRecognizer recognizer;
  final sherpa.VoiceActivityDetector vad;
  try {
    sherpa.initBindings();
    recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          transducer: sherpa.OfflineTransducerModelConfig(
            encoder: paths.encoder,
            decoder: paths.decoder,
            joiner: paths.joiner,
          ),
          tokens: paths.tokens,
          modelType: 'nemo_transducer',
          numThreads: math.min(4, Platform.numberOfProcessors),
          debug: false,
        ),
      ),
    );
    vad = sherpa.VoiceActivityDetector(
      config: sherpa.VadModelConfig(
        sileroVad: sherpa.SileroVadModelConfig(
          model: paths.vad,
          minSilenceDuration: 0.35,
          maxSpeechDuration: 12,
        ),
        debug: false,
      ),
      bufferSizeInSeconds: 30,
    );
  } on Object catch (error) {
    out.send('$error');
    return;
  }

  var epoch = 0;
  var open = Float32List(0);
  var fed = 0;
  var guessed = 0;
  var speaking = false;
  var scheduled = false;
  final flushes = <int>[];

  String hear(Float32List samples) {
    final stream = recognizer.createStream();
    try {
      stream.acceptWaveform(samples: samples, sampleRate: voiceRate);
      recognizer.decode(stream);
      return recognizer.getResult(stream).text.trim();
    } finally {
      stream.free();
    }
  }

  bool settle() {
    var settled = false;
    while (!vad.isEmpty()) {
      final segment = vad.front();
      vad.pop();
      out.send((epoch, true, hear(segment.samples)));
      settled = true;
    }
    return settled;
  }

  void clear() {
    open = Float32List(0);
    fed = 0;
    guessed = 0;
    speaking = false;
  }

  void pump() {
    scheduled = false;
    try {
      while (fed + _vadWindow <= open.length) {
        vad.acceptWaveform(
          Float32List.sublistView(open, fed, fed + _vadWindow),
        );
        fed += _vadWindow;
      }
      if (settle()) {
        open = Float32List.fromList(Float32List.sublistView(open, fed));
        fed = 0;
        guessed = 0;
        speaking = false;
      }
      speaking = speaking || vad.isDetected();
      if (!speaking && open.length > _lead * 2) {
        final cut = open.length - _lead;
        open = Float32List.fromList(Float32List.sublistView(open, cut));
        fed -= cut;
      } else if (speaking && open.length - guessed >= _guessEvery) {
        guessed = open.length;
        out.send((epoch, false, hear(open)));
      }
      if (flushes.isEmpty) return;
      vad.flush();
      settle();
      vad.reset();
      clear();
      flushes
        ..forEach(out.send)
        ..clear();
    } on Object catch (error) {
      out.send('$error');
    }
  }

  final input = ReceivePort();
  out.send(input.sendPort);
  input.listen((message) {
    switch (message) {
      case final Uint8List pcm:
        final samples = pcmSamples(pcm);
        open = Float32List(open.length + samples.length)
          ..setAll(0, open)
          ..setAll(open.length, samples);
      case ('flush', final int id):
        flushes.add(id);
      case ('reset', final int next):
        epoch = next;
        vad
          ..reset()
          ..clear();
        clear();
        flushes.clear();
        return;
    }
    if (!scheduled) {
      scheduled = true;
      Timer.run(pump);
    }
  });
}
