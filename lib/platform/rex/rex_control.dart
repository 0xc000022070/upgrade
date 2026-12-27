import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:upgrade/brand.dart';
import 'package:upgrade/platform/rex/rex_session.dart';
import 'package:upgrade/platform/rex/rex_socket.dart';
import 'package:upgrade/platform/ssh/host_failure.dart';

const _apiRevision = 31;

/// The server answered a request with a no.
final class RexRefusal implements Exception {
  const RexRefusal(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}

/// The request connection. It is this phone's client on the server: closing it hands the
/// terminals the phone had claimed to the next client waiting for them.
class RexControl {
  RexControl._(this._socket) {
    _socket.listen(_receive, onError: (Object _) {}, onDone: _finish);
  }

  static Future<RexControl> open(RexDial dial) async {
    final socket = await rexWebSocket(
      await dial(),
      path: '/api/control',
      protocol: 'rex.control.v1',
    );
    final control = RexControl._(socket);
    control._send({
      'type': 'hello',
      'api_revision': _apiRevision,
      'api_min_revision': _apiRevision,
      'client': {
        'kind': 'app',
        'name': appSlug,
        'version': '1',
        'platform': Platform.operatingSystem,
      },
    });
    await control._welcome.future;
    return control;
  }

  final WebSocket _socket;
  final _welcome = Completer<void>();
  final _ended = Completer<HostFailure>();
  final _waiting = <String, Completer<Object?>>{};
  var _serial = 0;

  /// Never an error: the reason the connection went is the value.
  Future<HostFailure> get ended => _ended.future;

  /// Requests run side by side on the server, so one that follows from another is sent
  /// only once the first has its answer.
  Future<Object?> call(String method, Map<String, Object?> payload) async {
    if (_ended.isCompleted) throw await ended;
    final id = '${++_serial}';
    final answer = _waiting[id] = Completer<Object?>();
    _send({'type': 'request', 'id': id, 'method': method, 'payload': payload});
    return answer.future;
  }

  Future<void> close() => _socket.close(WebSocketStatus.normalClosure);

  void _send(Map<String, Object?> message) => _socket.add(jsonEncode(message));

  void _receive(Object? message) {
    if (message is! String) return;
    switch (rexJson(message)) {
      case {'type': 'welcome'} when !_welcome.isCompleted:
        _welcome.complete();
      case {
        'type': 'response',
        'id': final String id,
        'error': {'code': final String code, 'message': final String message},
      }:
        _waiting.remove(id)?.completeError(RexRefusal(code, message));
      case {'type': 'response', 'id': final String id} && final response:
        _waiting.remove(id)?.complete(response['payload']);
    }
  }

  void _finish() {
    final failure = _socket.closeCode == WebSocketStatus.policyViolation
        ? HostFailure.rexUnavailable(
            'the rex server refused this app: ${_socket.closeReason}',
          )
        : const HostFailure.streamClosed('the rex server hung up');
    _ended.complete(failure);
    if (!_welcome.isCompleted) _welcome.completeError(failure);
    for (final answer in _waiting.values) {
      answer.completeError(failure);
    }
    _waiting.clear();
  }
}
