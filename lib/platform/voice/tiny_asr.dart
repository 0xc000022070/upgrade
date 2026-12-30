import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:upgrade/platform/voice/voice_pack.dart';

const tinyAsrFiles = <ModelFile>[
  (
    name: 'en-es-it-pt.tzf',
    bytes: 36923569,
    sha256: '93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3',
  ),
  (
    name: 'silero_vad.onnx',
    bytes: 2204103,
    sha256: 'f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31',
  ),
  (
    name: 'tinylid.bin',
    bytes: 4443098,
    sha256: 'fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc',
  ),
];

const _revision = '0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239';

Uri tinyAsrUrl(ModelFile file) => Uri.https(
  'huggingface.co',
  '/TelegramMessenger/TinyASR/resolve/$_revision/models/${file.name}.gz',
);

Iterable<(String, bool settled)> tinyAsrWords(String events) sync* {
  String words(Object? list) => [
    if (list is List)
      for (final word in list)
        if (word case {'text': final String text}) text,
  ].join(' ');

  for (final event in jsonDecode(events) as List) {
    switch (event) {
      case {'type': 'commit', 'words': final said}:
        yield (words(said), true);
      case {'type': 'partial', 'open': final open, 'tail': final tail}:
        yield ('${words(open)} ${words(tail)}'.trim(), false);
    }
  }
}

typedef _LoadFile = Pointer<Void> Function(
  Pointer<Utf8>,
  Pointer<Utf8>,
  Pointer<Uint8>,
  Size,
);
typedef _LoadFileDart = Pointer<Void> Function(
  Pointer<Utf8>,
  Pointer<Utf8>,
  Pointer<Uint8>,
  int,
);
typedef _Free = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _SessionNew = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Utf8>,
  Pointer<Void>,
  Uint32,
  Int,
  Pointer<Uint8>,
  Size,
);
typedef _SessionNewDart = Pointer<Void> Function(
  Pointer<Void>,
  Pointer<Utf8>,
  Pointer<Void>,
  int,
  int,
  Pointer<Uint8>,
  int,
);
typedef _Push = Pointer<Utf8> Function(Pointer<Void>, Pointer<Float>, Size);
typedef _PushDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Float>, int);
typedef _Finish = Pointer<Utf8> Function(Pointer<Void>);
typedef _LidLoad = Pointer<Void> Function(Pointer<Uint8>, Size);
typedef _LidLoadDart = Pointer<Void> Function(Pointer<Uint8>, int);
typedef _LidVad = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size);
typedef _LidVadDart = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _LidDetect = Int32 Function(
  Pointer<Void>,
  Pointer<Float>,
  Size,
  Pointer<Utf8>,
  Pointer<Uint8>,
  Size,
  Pointer<Float>,
);
typedef _LidDetectDart = int Function(
  Pointer<Void>,
  Pointer<Float>,
  int,
  Pointer<Utf8>,
  Pointer<Uint8>,
  int,
  Pointer<Float>,
);

class _Library {
  _Library(DynamicLibrary library)
    : loadFile = library.lookupFunction<_LoadFile, _LoadFileDart>(
        'tinyasr_load_file',
      ),
      free = library.lookupFunction<_Free, _FreeDart>('tinyasr_free'),
      sessionNew = library.lookupFunction<_SessionNew, _SessionNewDart>(
        'tinyasr_session_new',
      ),
      push = library.lookupFunction<_Push, _PushDart>('tinyasr_session_push'),
      finish = library.lookupFunction<_Finish, _Finish>(
        'tinyasr_session_finish',
      ),
      sessionFree = library.lookupFunction<_Free, _FreeDart>(
        'tinyasr_session_free',
      ),
      lidLoad = library.lookupFunction<_LidLoad, _LidLoadDart>('tinylid_load'),
      lidVad = library.lookupFunction<_LidVad, _LidVadDart>('tinylid_set_vad'),
      lidDetect = library.lookupFunction<_LidDetect, _LidDetectDart>(
        'tinylid_detect',
      ),
      lidFree = library.lookupFunction<_Free, _FreeDart>('tinylid_free');

  final _LoadFileDart loadFile;
  final _FreeDart free;
  final _SessionNewDart sessionNew;
  final _PushDart push;
  final _Finish finish;
  final _FreeDart sessionFree;
  final _LidLoadDart lidLoad;
  final _LidVadDart lidVad;
  final _LidDetectDart lidDetect;
  final _FreeDart lidFree;
}

const _languages = 'en,es,it,pt';

const _errorBytes = 512;

const _languageBytes = 32;

const _askEvery = voiceRate ~/ 2;

const _askFrom = voiceRate;

const _sure = 0.8;

const _askedEnough = voiceRate * 5;

const _silenceKept = voiceRate * 2;

// Finished without a pause, the library drops the words only its stream wrote.
const _silenceThatEnds = voiceRate * 16 ~/ 5;

SpeechEngine openTinyAsr(List<String> paths, Say say) {
  final [model, vad, languages] = paths;
  final library = _Library(DynamicLibrary.open('libtinyasr.so'));
  return using((arena) {
    final error = arena<Uint8>(_errorBytes);
    final models = library.loadFile(
      model.toNativeUtf8(allocator: arena),
      vad.toNativeUtf8(allocator: arena),
      error,
      _errorBytes,
    );
    if (models == nullptr) {
      throw TranscriptionFailed(error.cast<Utf8>().toDartString());
    }
    final (lidBytes, lidLength) = _read(languages, arena);
    final (vadBytes, vadLength) = _read(vad, arena);
    final lid = library.lidLoad(lidBytes, lidLength);
    if (lid == nullptr || library.lidVad(lid, vadBytes, vadLength) != 0) {
      throw const TranscriptionFailed('tinylid did not load');
    }
    return _TinyAsr(library, models, lid, say);
  });
}

(Pointer<Uint8>, int) _read(String path, Arena arena) {
  final bytes = File(path).readAsBytesSync();
  final native = arena<Uint8>(bytes.length);
  native.asTypedList(bytes.length).setAll(0, bytes);
  return (native, bytes.length);
}

class _TinyAsr implements SpeechEngine {
  _TinyAsr(this._library, this._models, this._lid, this._say);

  final _Library _library;
  final Pointer<Void> _models;
  final Pointer<Void> _lid;
  final Say _say;

  Pointer<Void> _session = nullptr;
  var _waiting = Float32List(0);
  var _askAt = _askFrom;

  @override
  void hear(Float32List samples) {
    if (_session != nullptr) return _push(samples);
    _waiting = joinSamples([_waiting, samples]);
    if (_waiting.length < _askAt) return;
    _askAt = _waiting.length + _askEvery;
    final (language, chance) = _detect();
    if (language == null) {
      if (_waiting.length > _silenceKept) {
        _waiting = _waiting.sublist(_waiting.length - _silenceKept);
        _askAt = _waiting.length + _askEvery;
      }
      return;
    }
    if (chance >= _sure || _waiting.length >= _askedEnough) _begin(language);
  }

  @override
  void finish() {
    if (_session == nullptr && _waiting.isNotEmpty) {
      final (language, _) = _detect();
      if (language != null) _begin(language);
    }
    if (_session != nullptr) {
      _push(Float32List(_silenceThatEnds));
      _tell(_library.finish(_session));
    }
    reset();
  }

  (String?, double) _detect() => using((arena) {
    final language = arena<Uint8>(_languageBytes);
    final chance = arena<Float>();
    final found = _library.lidDetect(
      _lid,
      _native(_waiting, arena),
      _waiting.length,
      _languages.toNativeUtf8(allocator: arena),
      language,
      _languageBytes,
      chance,
    );
    return found == 1
        ? (language.cast<Utf8>().toDartString(), chance.value)
        : (null, 0);
  });

  void _begin(String language) {
    using((arena) {
      final error = arena<Uint8>(_errorBytes);
      _session = _library.sessionNew(
        _models,
        language.toNativeUtf8(allocator: arena),
        nullptr,
        0,
        0,
        error,
        _errorBytes,
      );
      if (_session == nullptr) {
        throw TranscriptionFailed(error.cast<Utf8>().toDartString());
      }
    });
    _push(_waiting);
    _waiting = Float32List(0);
  }

  void _push(Float32List samples) => using((arena) {
    _tell(_library.push(_session, _native(samples, arena), samples.length));
  });

  void _tell(Pointer<Utf8> events) {
    if (events == nullptr) return;
    for (final (text, settled) in tinyAsrWords(events.toDartString())) {
      _say(text, settled: settled);
    }
  }

  @override
  void reset() {
    _library.sessionFree(_session);
    _session = nullptr;
    _waiting = Float32List(0);
    _askAt = _askFrom;
  }

  @override
  void free() {
    reset();
    _library.lidFree(_lid);
    _library.free(_models);
  }
}

Pointer<Float> _native(Float32List samples, Arena arena) {
  final native = arena<Float>(samples.length);
  native.asTypedList(samples.length).setAll(0, samples);
  return native;
}
