import 'dart:convert';
import 'dart:typed_data';

import 'package:upgrade/platform/rex/rex_session.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

sealed class RexEvent {
  const RexEvent();
}

/// The whole terminal in Ghostty's snapshot format. Every stream opens with one.
final class RexSnapshot extends RexEvent {
  const RexSnapshot(this.bytes);

  final Uint8List bytes;
}

final class RexOutput extends RexEvent {
  const RexOutput(this.bytes);

  final Uint8List bytes;
}

/// The terminal took a size, set by the client that owned it then.
final class RexResized extends RexEvent {
  const RexResized(this.owner);

  final String? owner;
}

final class RexExited extends RexEvent {
  const RexExited(this.code);

  final int? code;
}

/// Another client gave the terminal its own size. Its output is withheld until this phone
/// types, which claims the terminal back and brings a fresh [RexSnapshot].
final class RexDisplaced extends RexEvent {
  const RexDisplaced();
}

/// Splits a terminal stream into what the program wrote and what Rex says about it.
///
/// Rex puts its own messages between the program's bytes as `ESC _ rex1;<nonce>;<json> ESC \`.
/// The nonce is new for each stream, so a program cannot print one that passes.
class RexStreamDecoder {
  RexStreamDecoder._(BigInt nonce)
    : _opening = ascii.encode('\x1b_rex1;$nonce;');

  /// Reads the server's answer to a stream's hello.
  factory RexStreamDecoder.welcomed(Uint8List answer) {
    if (answer.length != _welcomeLength || answer.first != _welcome) {
      throw HostFailure.streamClosed(
        'rex refused the stream: ${answer.take(2).toList()}',
      );
    }
    final nonce = ByteData.sublistView(answer).getInt64(24, Endian.little);
    return RexStreamDecoder._(BigInt.from(nonce).toUnsigned(64));
  }

  static const _welcome = 0x81;
  static const _welcomeLength = 32;
  static final _closing = ascii.encode('\x1b\\');

  final Uint8List _opening;

  /// The end of the last chunk, when a message may have started in it.
  var _held = Uint8List(0);

  /// Everything before the first message, and null once that has come.
  BytesBuilder? _snapshot = BytesBuilder(copy: false);

  List<RexEvent> add(Uint8List chunk) {
    final events = <RexEvent>[];
    var rest = _held.isEmpty ? chunk : Uint8List.fromList([..._held, ...chunk]);
    while (true) {
      final start = _find(_opening, rest);
      if (start == rest.length || !_startsWith(_opening, rest, start)) {
        _program(Uint8List.sublistView(rest, 0, start), events);
        _held = Uint8List.sublistView(rest, start);
        return events;
      }
      final body = start + _opening.length;
      final end = _find(_closing, rest, body);
      _program(Uint8List.sublistView(rest, 0, start), events);
      if (!_startsWith(_closing, rest, end)) {
        _held = Uint8List.sublistView(rest, start);
        return events;
      }
      _message(Uint8List.sublistView(rest, body, end), events);
      rest = Uint8List.sublistView(rest, end + _closing.length);
    }
  }

  void _program(Uint8List bytes, List<RexEvent> events) {
    if (bytes.isEmpty) return;
    final snapshot = _snapshot;
    snapshot == null ? events.add(RexOutput(bytes)) : snapshot.add(bytes);
  }

  void _message(Uint8List json, List<RexEvent> events) {
    if (_snapshot case final snapshot?) {
      events.add(RexSnapshot(snapshot.takeBytes()));
      _snapshot = null;
    }
    final message = rexJson(utf8.decode(json, allowMalformed: true));
    if (message is! Map) return;
    switch (message['type']) {
      case 'resize':
        final owner = message['owner'];
        events.add(RexResized(owner is String ? owner : null));
      case 'child_exited':
        final code = message['exit_code'];
        events.add(RexExited(code is int ? code : null));
    }
  }

  /// Where [pattern] starts in [bytes], or where the bytes end partway into it, or the
  /// length of [bytes].
  static int _find(Uint8List pattern, Uint8List bytes, [int from = 0]) {
    var at = from;
    while (true) {
      at = bytes.indexOf(pattern.first, at);
      if (at < 0) return bytes.length;
      var matched = 1;
      while (matched < pattern.length &&
          at + matched < bytes.length &&
          bytes[at + matched] == pattern[matched]) {
        matched++;
      }
      if (matched == pattern.length || at + matched == bytes.length) return at;
      at++;
    }
  }

  static bool _startsWith(Uint8List pattern, Uint8List bytes, int at) {
    if (bytes.length - at < pattern.length) return false;
    for (var i = 0; i < pattern.length; i++) {
      if (bytes[at + i] != pattern[i]) return false;
    }
    return true;
  }
}
