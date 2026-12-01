import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:upgrade/platform/voice/voice_pack.dart';

sealed class VoicePackState {
  const VoicePackState();
}

final class VoicePackOff extends VoicePackState {
  const VoicePackOff({this.fault});

  final ModelFault? fault;
}

final class VoicePackFetching extends VoicePackState {
  const VoicePackFetching(this.progress);

  final double progress;
}

final class VoicePackReady extends VoicePackState {
  const VoicePackReady();
}

final voicePackStoreProvider = FutureProvider<ModelStore>((ref) async {
  final support = await getApplicationSupportDirectory();
  final models = p.join(support.path, 'models');
  for (final old in const ['whisper-base', 'whisper-small']) {
    final left = Directory(p.join(models, old));
    if (await left.exists()) await left.delete(recursive: true);
  }
  return ModelStore(
    directory: Directory(p.join(models, 'voice-pack')),
    files: voicePackFiles,
    url: voicePackUrl,
  );
});

class VoicePack extends Notifier<VoicePackState> {
  ModelStore? _store;
  VoiceTranscriber? _transcriber;
  Future<void>? _run;
  late Future<void> _settled;
  var _gone = false;

  @override
  VoicePackState build() {
    ref.onDispose(() {
      _gone = true;
      _store?.cancel();
      _transcriber?.close();
    });
    _settled = _settle();
    return const VoicePackOff();
  }

  Transcriber? get transcriber {
    final store = _store;
    if (state is! VoicePackReady || store == null) return null;
    return _transcriber ??= VoiceTranscriber(store);
  }

  Future<ModelStore?> _ready() async {
    try {
      return _store ??= await ref.read(voicePackStoreProvider.future);
    } on Object {
      // ignored: no store dir means no pack, which callers show as off.
      return null;
    }
  }

  Future<void> _settle() async {
    final store = await _ready();
    if (store == null) return;
    if (await store.ready()) {
      if (!_gone && state is VoicePackOff) state = const VoicePackReady();
    } else {
      await store.delete();
    }
  }

  Future<void> enable() async {
    if (state is! VoicePackOff) return;
    state = const VoicePackFetching(0);
    await _settled;
    await _run;
    if (_gone || state is! VoicePackFetching) return;
    final store = await _ready();
    if (store == null) {
      state = const VoicePackOff(fault: ModelFault.failed);
      return;
    }
    final run = _fetch(store);
    _run = run;
    await run;
  }

  Future<void> _fetch(ModelStore store) async {
    var shown = 0;
    try {
      await store.fetch((progress) {
        final percent = (progress * 100).floor();
        if (percent == shown || _gone || state is! VoicePackFetching) return;
        shown = percent;
        state = VoicePackFetching(progress);
      });
      if (!_gone && state is VoicePackFetching) state = const VoicePackReady();
    } on ModelFetchException catch (error) {
      if (_gone || error.fault == ModelFault.cancelled) return;
      if (state is VoicePackFetching) state = VoicePackOff(fault: error.fault);
    }
  }

  Future<void> disable() async {
    state = const VoicePackOff();
    _transcriber?.close();
    _transcriber = null;
    final store = await _ready();
    store?.cancel();
    await _run;
    if (state is VoicePackOff) await store?.delete();
  }
}

final voicePackProvider = NotifierProvider<VoicePack, VoicePackState>(
  VoicePack.new,
);

final voiceProvider = Provider<Transcriber? Function()>((ref) {
  ref.read(voicePackProvider);
  return () => ref.read(voicePackProvider.notifier).transcriber;
});
