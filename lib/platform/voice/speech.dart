import 'dart:async';

import 'package:flutter/services.dart';
import 'package:upgrade/platform/channels.dart';

enum SpeechStart { listening, granted, denied, unavailable }

sealed class SpeechEvent {
  const SpeechEvent();

  static SpeechEvent? parse(Object? arguments) {
    if (arguments is! Map) return null;
    final level = arguments['level'];
    final data = arguments['data'];
    return switch (arguments['type']) {
      'level' when level is num => SpeechLevel(level.toDouble().clamp(0, 1)),
      'pcm' when data is Uint8List => SpeechPcm(data),
      'cut' => const SpeechCut(),
      _ => null,
    };
  }
}

final class SpeechLevel extends SpeechEvent {
  const SpeechLevel(this.level);

  final double level;
}

final class SpeechPcm extends SpeechEvent {
  const SpeechPcm(this.data);

  final Uint8List data;
}

final class SpeechCut extends SpeechEvent {
  const SpeechCut();
}

abstract final class Speech {
  static const _channel = MethodChannel(Channels.speech);

  static final _events = StreamController<SpeechEvent>.broadcast(
    onListen: () => _channel.setMethodCallHandler(_onCall),
  );

  static Stream<SpeechEvent> get events => _events.stream;

  static Future<void> _onCall(MethodCall call) async {
    if (call.method != 'event') return;
    final event = SpeechEvent.parse(call.arguments);
    if (event != null) _events.add(event);
  }

  static Future<SpeechStart> record() async {
    final answer = await failSoft(
      () => _channel.invokeMethod<String>('record'),
      null,
    );
    return SpeechStart.values.asNameMap()[answer] ?? SpeechStart.unavailable;
  }

  static Future<bool> finish() => failSoft(
    () async => await _channel.invokeMethod<bool>('finish') ?? false,
    false,
  );

  /// No caller can act on a failure, and the row's × still resets a stuck one.
  static Future<void> discard() =>
      failSoft(() => _channel.invokeMethod<void>('discard'), null);
}
