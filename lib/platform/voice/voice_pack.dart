import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

typedef ModelFile = ({String name, int bytes, String sha256});

const voiceRate = 16000;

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
    final source = url(file);
    final request = await client.getUrl(source).timeout(_fetchWait);
    final response = await request.close().timeout(_fetchWait);
    if (response.statusCode != HttpStatus.ok) {
      throw const ModelFetchException(ModelFault.failed);
    }
    final Stream<List<int>> body = response.timeout(_fetchWait);
    final part = File('${target.path}.part');
    final sink = part.openWrite();
    final digest = _DigestSink();
    final hashing = sha256.startChunkedConversion(digest);
    var got = 0;
    try {
      await for (final chunk
          in source.path.endsWith('.gz')
              ? body.transform(gzip.decoder)
              : body) {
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

Float32List joinSamples(List<Float32List> parts) {
  final all = Float32List(parts.fold(0, (sum, part) => sum + part.length));
  var at = 0;
  for (final part in parts) {
    all.setAll(at, part);
    at += part.length;
  }
  return all;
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

typedef Say = void Function(String text, {required bool settled});

abstract interface class SpeechEngine {
  void hear(Float32List samples);

  void finish();

  void reset();

  void free();
}

typedef OpenEngine = SpeechEngine Function(List<String> paths, Say say);

class VoiceTranscriber implements Transcriber {
  VoiceTranscriber(ModelStore store, this._open)
    : _paths = [for (final file in store.files) store.path(file)];

  final List<String> _paths;
  final OpenEngine _open;
  final _heard = StreamController<Heard>.broadcast();
  final _flushes = <int, Completer<void>>{};
  Future<SendPort>? _worker;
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
      final current = identical(_replies, replies);
      switch (message) {
        case final SendPort worker:
          ready.complete(worker);
        case final int flushed:
          _flushes.remove(flushed)?.complete();
        case (final int epoch, final bool settled, final String text):
          if (!current || epoch != _epoch) return;
          _heard.add(settled ? HeardSettled(text) : HeardPartial(text));
        case _:
          if (message == null) replies.close();
          if (!ready.isCompleted) {
            ready.completeError(TranscriptionFailed('$message'));
          }
          if (current) {
            _heard.add(const HeardFailed());
            close();
          }
      }
    });
    try {
      await Isolate.spawn(_serve, (
        replies.sendPort,
        _paths,
        _open,
      ), onExit: replies.sendPort);
      return await ready.future;
    } on Object {
      replies.close();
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
    unawaited(
      _worker?.then<void>((worker) => worker.send('close'), onError: (_) {}),
    );
    _worker = null;
    _replies = null;
    _epoch = 0;
    for (final flush in _flushes.values) {
      flush.completeError(const TranscriptionFailed('closed'));
    }
    _flushes.clear();
  }
}

void _serve((SendPort, List<String>, OpenEngine) start) {
  final (out, paths, open) = start;
  var epoch = 0;
  final SpeechEngine engine;
  try {
    engine = open(
      paths,
      (text, {required settled}) => out.send((epoch, settled, text)),
    );
  } on Object catch (error) {
    out.send('$error');
    return;
  }

  var waiting = <Float32List>[];
  var scheduled = false;
  final flushes = <int>[];

  void pump() {
    scheduled = false;
    try {
      if (waiting.isNotEmpty) {
        final samples = joinSamples(waiting);
        waiting = [];
        engine.hear(samples);
      }
      if (flushes.isEmpty) return;
      engine.finish();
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
        waiting.add(pcmSamples(pcm));
      case ('flush', final int id):
        flushes.add(id);
      case ('reset', final int next):
        epoch = next;
        engine.reset();
        waiting = [];
        flushes.clear();
        return;
      case 'close':
        // A pump already scheduled must find nothing to give the freed engine.
        waiting = [];
        flushes.clear();
        input.close();
        engine.free();
        return;
    }
    if (!scheduled) {
      scheduled = true;
      Timer.run(pump);
    }
  });
}
