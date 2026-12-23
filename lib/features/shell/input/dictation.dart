import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:upgrade/application/voice_pack.dart';
import 'package:upgrade/platform/voice/mic_relay.dart';
import 'package:upgrade/platform/voice/speech.dart';
import 'package:upgrade/platform/voice/voice_pack.dart';
import 'package:upgrade/features/shell/session/shell_sessions.dart';

const voiceHold = Duration(milliseconds: 400);

const _failureShown = Duration(seconds: 2);

const _adviceShown = Duration(seconds: 5);

const _micDenied = 'MIC DENIED';

const _noPack = 'NO VOICE PACK';

const _recordingFailed = 'RECORDING FAILED';

const _voiceFailed = 'VOICE FAILED';

const _noHostAudio = 'NO HOST AUDIO';

const _deaf = 'CLAUDE DID NOT LISTEN';

/// Claude Code reads a held key from the repeats: it ends the hold when none comes for
/// 120 ms.
const _spaceEvery = Duration(milliseconds: 30);

const _listenWithin = Duration(seconds: 3);

const _playOut = Duration(seconds: 5);

const _getPack = 'GET THE VOICE PACK IN SYS\u00a0·\u00a0VOICE';

const _advice = {
  _micDenied: 'ALLOW THE MICROPHONE IN ANDROID SETTINGS',
  _recordingFailed: 'TRY AGAIN',
  _voiceFailed: 'TRY AGAIN',
  _noHostAudio: 'THE HOST NEEDS PIPEWIRE OR PULSEAUDIO',
  _deaf: 'TURN ON VOICE IN CLAUDE CODE',
};

String? _relayFailure((int?, String) exit) => switch (exit) {
  (0, _) => null,
  (3, _) => _noHostAudio,
  _ => _voiceFailed,
};

String appendWords(String draft, String words) {
  if (words.isEmpty) return draft;
  final head = draft.trimRight();
  return head.isEmpty ? words : '$head $words';
}

String retype(String typed, String target) {
  final a = typed.runes.toList();
  final b = target.runes.toList();
  var same = 0;
  while (same < a.length && same < b.length && a[same] == b[same]) {
    same++;
  }
  return '\x7f' * (a.length - same) + String.fromCharCodes(b.skip(same));
}

enum _Phase { idle, starting, listening, finishing, failed }

typedef VoiceLevels = (double latest, double before, double oldest);

const _quiet = (0.0, 0.0, 0.0);

class ShellDictation extends ChangeNotifier {
  ShellDictation({
    required this.onType,
    required this.onLanded,
    this.voice,
    this.relay,
    Stream<SpeechEvent>? events,
  }) {
    _events = (events ?? Speech.events).listen(_onEvent);
  }

  final void Function(ShellSession session, String keys) onType;

  final void Function(ShellSession session) onLanded;

  final Transcriber? Function()? voice;

  final Future<MicRelay?>? Function(ShellSession session)? relay;

  late final StreamSubscription<SpeechEvent> _events;

  var _phase = _Phase.idle;
  var _run = 0;
  Transcriber? _voice;
  StreamSubscription<Heard>? _hears;
  ShellSession? _session;
  Timer? _hold;
  bool _held = false;
  bool _latched = false;

  bool? _liftedHeld;
  bool _stopOnLift = false;
  final _settled = <String>[];
  String _partial = '';
  String _typed = '';
  String? _failure;
  Timer? _clear;
  final _levels = ValueNotifier<VoiceLevels>(_quiet);

  MicRelay? _relay;
  StreamSubscription<String>? _relayLines;
  List<Uint8List>? _early;
  Timer? _spaces;
  var _spacesSent = 0;
  Timer? _deafTimer;
  var _listened = false;
  Completer<String?>? _played;

  ValueListenable<VoiceLevels> get levels => _levels;

  bool get finishing => _phase == _Phase.finishing;

  bool get latched => _latched;

  bool get hearing =>
      _phase == _Phase.starting ||
      _phase == _Phase.listening ||
      _phase == _Phase.finishing;

  bool get failed => _phase == _Phase.failed;

  bool get claudeHears =>
      _relay != null && _listened && _phase == _Phase.listening;

  String get heard => appendWords(_settled.join(' '), _partial.trim());

  String? get failure => _failure;

  VoicePackState _pack = const VoicePackOff();

  set pack(VoicePackState pack) {
    _pack = pack;
    if (failed && _failure == _noPack) notifyListeners();
  }

  String? get advice => _failure == _noPack
      ? switch (_pack) {
          VoicePackReady() => 'TRY AGAIN',
          VoicePackFetching(:final progress) =>
            'VOICE PACK DOWNLOADING\u00a0·\u00a0${(progress * 100).floor()}%',
          VoicePackOff() => _getPack,
        }
      : _advice[_failure];

  ShellSession? get session => _session;

  Future<void> press(ShellSession session) async {
    if (_phase == _Phase.listening || (_phase == _Phase.starting && _latched)) {
      _stopOnLift = true;
      return;
    }
    if (hearing) return;
    _reset(notify: false);
    final route = relay?.call(session);
    if (route == null) return _hear(session, null);
    _phase = _Phase.starting;
    _session = session;
    _hold = Timer(voiceHold, () => _held = true);
    _early = [];
    final run = _run;
    notifyListeners();
    final recording = Speech.record();
    final MicRelay? host;
    try {
      host = await route;
    } on Object {
      if (run == _run) _fail(_voiceFailed);
      _drop(recording);
      return;
    }
    if (run != _run) {
      host?.abort();
      _drop(recording);
      return;
    }
    if (host == null) return _hear(session, recording);
    _route(host, session, run);
    _started(await recording, run);
  }

  void _drop(Future<SpeechStart> recording) => unawaited(
    recording.then((answer) async {
      if (answer == SpeechStart.listening) await Speech.discard();
    }),
  );

  Future<void> _hear(
    ShellSession session,
    Future<SpeechStart>? recording,
  ) async {
    final voice = _voice = this.voice?.call();
    if (voice == null) {
      if (recording != null) _drop(recording);
      _fail(_noPack);
      return;
    }
    _phase = _Phase.starting;
    _session = session;
    if (recording == null) _hold = Timer(voiceHold, () => _held = true);
    voice.warm();
    _hears = voice.heard.listen(_onHeard);
    _early?.forEach(voice.feed);
    _early = null;
    final run = _run;
    notifyListeners();
    _started(await (recording ?? Speech.record()), run);
  }

  void _route(MicRelay relay, ShellSession session, int run) {
    _relay = relay;
    _early?.forEach(relay.feed);
    _early = null;
    final played = _played = Completer();
    _spaces = Timer.periodic(_spaceEvery, (_) {
      if (session.retired) return;
      onType(session, ' ');
      _spacesSent++;
    });
    _deafTimer = Timer(_listenWithin, () {
      if (_listened) return;
      _failure ??= _deaf;
      done();
    });
    _relayLines = relay.lines.listen((line) {
      if (line == 'heard' && !_listened) {
        _listened = true;
        notifyListeners();
      }
      if (line == 'done' && !played.isCompleted) played.complete(null);
    }, onError: (Object _) {});
    unawaited(
      relay.exited.then((exit) {
        if (run != _run || played.isCompleted) return;
        final failure = _relayFailure(exit);
        played.complete(failure);
        if (failure == null) return;
        _failure ??= failure;
        done();
      }),
    );
  }

  void _eraseSpaces() {
    _spaces?.cancel();
    final session = _session;
    if (session != null && !session.retired && _spacesSent > 0) {
      onType(session, '\x7f' * _spacesSent);
    }
    _spacesSent = 0;
  }

  void _started(SpeechStart answer, int run) {
    if (_phase != _Phase.starting || run != _run) {
      if (answer == SpeechStart.listening) unawaited(Speech.discard());
      return;
    }
    switch (answer) {
      case SpeechStart.listening:
        _phase = _Phase.listening;
        notifyListeners();
        switch (_liftedHeld) {
          case true:
            done();
          case false:
            _latched = true;
          case null:
            break;
        }
      case SpeechStart.granted:
        _reset();
      case SpeechStart.denied:
        _fail(_micDenied);
      case SpeechStart.unavailable:
        _fail(_recordingFailed);
    }
  }

  void lift() {
    switch (_phase) {
      case _Phase.starting when _stopOnLift:
        _stopOnLift = false;
        _liftedHeld = true;
      case _Phase.starting:
        _liftedHeld ??= _held;
      case _Phase.listening:
        if (_stopOnLift || (_held && !_latched)) {
          done();
        } else if (!_latched) {
          _latched = true;
          notifyListeners();
        }
      case _Phase.idle || _Phase.finishing || _Phase.failed:
        break;
    }
  }

  void done() {
    _stopOnLift = false;
    switch (_phase) {
      case _Phase.listening:
        _phase = _Phase.finishing;
        _levels.value = _quiet;
        notifyListeners();
        unawaited(_collect());
      case _Phase.starting:
        _liftedHeld = true;
      case _Phase.idle || _Phase.finishing || _Phase.failed:
        break;
    }
  }

  void cancel() {
    final session = _session;
    if (session != null && !session.retired && _typed.isNotEmpty) {
      onType(session, '\x7f' * _typed.runes.length);
    }
    if (_relay != null && _listened) {
      _spaces?.cancel();
      if (session != null && !session.retired) onType(session, '\x1b');
    }
    if (hearing) {
      unawaited(Speech.discard());
      _voice?.drop();
    }
    _reset();
  }

  Future<void> _collect() async {
    final run = _run;
    if (_relay case final relay?) {
      final recorded = await Speech.finish();
      relay.end();
      final failure = await _played!.future.timeout(
        _playOut,
        onTimeout: () => _voiceFailed,
      );
      if (run != _run) return;
      _failure ??= !recorded
          ? _recordingFailed
          : failure ?? (_listened ? null : _deaf);
      _finish();
      return;
    }
    final voice = _voice!;
    String? failure;
    if (!await Speech.finish()) {
      failure = _recordingFailed;
    } else {
      try {
        await voice.flush();
      } on Object {
        failure = _voiceFailed;
      }
    }
    if (run != _run) return;
    _failure ??= failure;
    _finish();
  }

  void _onEvent(SpeechEvent event) {
    if (!hearing) return;
    switch (event) {
      case SpeechLevel(:final level):
        if (_phase != _Phase.listening) return;
        final (latest, before, _) = _levels.value;
        _levels.value = (level, latest, before);
      case SpeechPcm(:final data):
        if (_early case final early?) {
          early.add(data);
        } else if (_relay case final relay?) {
          relay.feed(data);
        } else if (_phase != _Phase.starting) {
          _voice?.feed(data);
        }
      case SpeechCut():
        if (_phase == _Phase.listening) done();
    }
  }

  void _onHeard(Heard heard) {
    if (!hearing) return;
    switch (heard) {
      case HeardPartial(:final text):
        _partial = text;
      case HeardSettled(:final text):
        if (text.isNotEmpty) _settled.add(text);
        _partial = '';
      case HeardFailed():
        _failure = _voiceFailed;
        done();
    }
    _type();
  }

  void _type() {
    final session = _session;
    if (session == null || session.retired) return;
    final target = heard;
    final keys = retype(_typed, target);
    _typed = target;
    if (keys.isNotEmpty) onType(session, keys);
  }

  void _finish() {
    final failure = _failure;
    final typed = _typed;
    final session = _session;
    final listened = _listened;
    _reset();
    if (failure != null) {
      _fail(failure);
    } else if (typed.isEmpty && !listened) {
      _fail('NOTHING HEARD');
    }
    if ((typed.isNotEmpty || listened) && session != null && !session.retired) {
      onLanded(session);
    }
  }

  void _unroute() {
    if (_relay != null && !_listened) _eraseSpaces();
    _spaces?.cancel();
    _spaces = null;
    _spacesSent = 0;
    _deafTimer?.cancel();
    unawaited(_relayLines?.cancel());
    _relayLines = null;
    _relay?.abort();
    _relay = null;
    _played = null;
    _early = null;
    _listened = false;
  }

  void _fail(String reason) {
    _unroute();
    _phase = _Phase.failed;
    _latched = false;
    _failure = reason;
    _clear?.cancel();
    _clear = Timer(advice != null ? _adviceShown : _failureShown, _reset);
    notifyListeners();
  }

  void _reset({bool notify = true}) {
    _clear?.cancel();
    _hold?.cancel();
    unawaited(_hears?.cancel());
    _hears = null;
    _unroute();
    _run++;
    _levels.value = _quiet;
    _phase = _Phase.idle;
    _session = null;
    _held = false;
    _latched = false;
    _liftedHeld = null;
    _stopOnLift = false;
    _settled.clear();
    _partial = '';
    _typed = '';
    _failure = null;
    if (notify) notifyListeners();
  }

  @override
  void dispose() {
    _clear?.cancel();
    _hold?.cancel();
    if (_relay != null && _listened) {
      final session = _session;
      if (session != null && !session.retired) onType(session, '\x1b');
    }
    _unroute();
    unawaited(_events.cancel());
    unawaited(_hears?.cancel());
    if (hearing) {
      unawaited(Speech.discard());
      _voice?.drop();
    }
    _levels.dispose();
    super.dispose();
  }
}
