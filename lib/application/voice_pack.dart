import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:upgrade/application/providers.dart';
import 'package:upgrade/data/repositories/settings_repository.dart';
import 'package:upgrade/platform/voice/voice_model.dart';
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

final _modelsDirectoryProvider = FutureProvider<String>((ref) async {
  final support = await getApplicationSupportDirectory();
  final models = p.join(support.path, 'models');
  for (final old in const ['whisper-base', 'whisper-small']) {
    final left = Directory(p.join(models, old));
    if (await left.exists()) await left.delete(recursive: true);
  }
  return models;
});

final voicePackStoreProvider = FutureProvider.family<ModelStore, VoiceModel>(
  (ref, model) async => ModelStore(
    directory: Directory(
      p.join(await ref.watch(_modelsDirectoryProvider.future), model.directory),
    ),
    files: model.files,
    url: model.url,
  ),
);

class VoicePack extends Notifier<VoicePackState> {
  VoicePack(this.model);

  final VoiceModel model;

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
    return _transcriber ??= VoiceTranscriber(store, model.open);
  }

  void rest() {
    _transcriber?.close();
    _transcriber = null;
  }

  Future<ModelStore?> _ready() async {
    try {
      return _store ??= await ref.read(voicePackStoreProvider(model).future);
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
    rest();
    final store = await _ready();
    store?.cancel();
    await _run;
    if (state is VoicePackOff) await store?.delete();
  }
}

final voiceModelProvider =
    NotifierProvider.family<VoicePack, VoicePackState, VoiceModel>(
      VoicePack.new,
    );

final voicePackProvider = Provider<VoicePackState>((ref) {
  final packs = [
    for (final model in VoiceModel.values) ref.watch(voiceModelProvider(model)),
  ];
  return packs.whereType<VoicePackReady>().firstOrNull ??
      packs.whereType<VoicePackFetching>().firstOrNull ??
      const VoicePackOff();
});

class VoiceChoice extends Notifier<VoiceModel?> {
  @override
  VoiceModel? build() {
    unawaited(_load());
    return null;
  }

  Future<void> _load() async {
    final name = await ref
        .read(settingsRepositoryProvider)
        .text(SettingsRepository.voiceModel, orElse: '');
    if (ref.mounted) state ??= VoiceModel.values.asNameMap()[name];
  }

  Future<void> choose(VoiceModel model) {
    state = model;
    return ref
        .read(settingsRepositoryProvider)
        .setText(SettingsRepository.voiceModel, model.name);
  }
}

final voiceChoiceProvider = NotifierProvider<VoiceChoice, VoiceModel?>(
  VoiceChoice.new,
);

final voiceHearingProvider = Provider<VoiceModel?>((ref) {
  final ready = [
    for (final model in VoiceModel.values)
      if (ref.watch(voiceModelProvider(model)) is VoicePackReady) model,
  ];
  final chosen = ref.watch(voiceChoiceProvider);
  return ready.contains(chosen) ? chosen : ready.firstOrNull;
});

final voiceProvider = Provider<Transcriber? Function()>((ref) {
  ref.read(voiceHearingProvider);
  return () {
    final hearing = ref.read(voiceHearingProvider);
    for (final model in VoiceModel.values) {
      if (model != hearing) ref.read(voiceModelProvider(model).notifier).rest();
    }
    return hearing == null
        ? null
        : ref.read(voiceModelProvider(hearing).notifier).transcriber;
  };
});
